# 1. Resource Group
resource "azurerm_resource_group" "rg" {
  name     = "${var.prefix}-rg"
  location = var.location

  tags = {
    Environment = "Lab"
    Project     = "azure-terraform-docker-lab"
  }
}

# 2. Virtual Network (VNet)
resource "azurerm_virtual_network" "vnet" {
  name                = "${var.prefix}-vnet"
  address_space       = ["10.0.0.0/16"]
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name

  tags = {
    Environment = "Lab"
  }
}

# 3. Subnet da VM
resource "azurerm_subnet" "subnet_vm" {
  name                 = "${var.prefix}-subnet-vm"
  resource_group_name  = azurerm_resource_group.rg.name
  virtual_network_name = azurerm_virtual_network.vnet.name
  address_prefixes     = ["10.0.1.0/24"]
}

# 4. Subnet do ACI (com Delegação para Containers)
resource "azurerm_subnet" "subnet_aci" {
  name                 = "${var.prefix}-subnet-aci"
  resource_group_name  = azurerm_resource_group.rg.name
  virtual_network_name = azurerm_virtual_network.vnet.name
  address_prefixes     = ["10.0.2.0/24"]

  delegation {
    name = "aci-delegation"

    service_delegation {
      name    = "Microsoft.ContainerInstance/containerGroups"
      actions = ["Microsoft.Network/virtualNetworks/subnets/action"]
    }
  }
}

# 5. IP Público da VM
resource "azurerm_public_ip" "pip_vm" {
  name                = "${var.prefix}-vm-pip"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name
  allocation_method   = "Static"
  sku                 = "Standard"
}

# 6. Network Security Group (NSG) da VM
resource "azurerm_network_security_group" "nsg_vm" {
  name                = "${var.prefix}-vm-nsg"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name

  security_rule {
    name                       = "AllowSSH"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "22"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }

  security_rule {
    name                       = "AllowNodeExporterFromACI"
    priority                   = 110
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "9100"
    source_address_prefix      = "10.0.2.0/24"
    destination_address_prefix = "*"
  }
}

# 7. Placa de Rede (NIC) e Associação com o NSG
resource "azurerm_network_interface" "nic_vm" {
  name                = "${var.prefix}-vm-nic"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name

  ip_configuration {
    name                          = "internal"
    subnet_id                     = azurerm_subnet.subnet_vm.id
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id          = azurerm_public_ip.pip_vm.id
  }
}

resource "azurerm_network_interface_security_group_association" "nic_nsg_vm" {
  network_interface_id      = azurerm_network_interface.nic_vm.id
  network_security_group_id = azurerm_network_security_group.nsg_vm.id
}

# 8. Máquina Virtual Linux (Ubuntu 24.04 LTS)
resource "azurerm_linux_virtual_machine" "vm" {
  name                = "${var.prefix}-vm"
  resource_group_name = azurerm_resource_group.rg.name
  location            = azurerm_resource_group.rg.location
  size                = "Standard_B1s"
  admin_username      = var.admin_username

  network_interface_ids = [
    azurerm_network_interface.nic_vm.id,
  ]

  admin_ssh_key {
    username   = var.admin_username
    public_key = file(var.ssh_public_key_path)
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Standard_LRS"
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "ubuntu-24_04-lts"
    sku       = "server"
    version   = "latest"
  }

  custom_data = filebase64("${path.module}/scripts/setup_vm.py")
}

# 9. Azure Container Instance (Prometheus + Grafana)
resource "azurerm_container_group" "aci" {
  name                = "${var.prefix}-aci"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name
  ip_address_type     = "Private"
  os_type             = "Linux"
  subnet_ids          = [azurerm_subnet.subnet_aci.id]

  container {
    name   = "prometheus"
    image  = "quay.io/prometheus/prometheus:latest"
    cpu    = "0.5"
    memory = "0.5"

    ports {
      port     = 9090
      protocol = "TCP"
    }

    volume {
      name       = "prometheus-config"
      mount_path = "/etc/prometheus"
      read_only  = true

      secret = {
        "prometheus.yml" = base64encode(<<-EOF
          global:
            scrape_interval: 15s

          scrape_configs:
            - job_name: 'vm-node-exporter'
              static_configs:
                - targets: ['${azurerm_network_interface.nic_vm.private_ip_address}:9100']
        EOF
        )
      }
    }
  }

  container {
    name   = "grafana"
    image  = "grafana/grafana:latest"
    cpu    = "0.5"
    memory = "1.0"

    ports {
      port     = 3000
      protocol = "TCP"
    }

    environment_variables = {
      GF_SECURITY_ADMIN_USER     = "admin"
      GF_SECURITY_ADMIN_PASSWORD = "admin"
    }

    # 9.1. Configura o Prometheus automaticamente como Data Source
    volume {
      name       = "grafana-datasources"
      mount_path = "/etc/grafana/provisioning/datasources"
      read_only  = true

      secret = {
        "datasource.yml" = base64encode(<<-EOF
              apiVersion: 1
              datasources:
                - name: Prometheus
                  type: prometheus
                  uid: prometheus
                  access: proxy
                  url: http://localhost:9090
                  isDefault: true
                  editable: true
            EOF
        )
      }
    }

    # 9.2. Aponta ao Grafana qual pasta contém os JSONs de dashboard
    volume {
      name       = "grafana-dashboards-cfg"
      mount_path = "/etc/grafana/provisioning/dashboards"
      read_only  = true

      secret = {
        "dashboard.yml" = base64encode(<<-EOF
              apiVersion: 1
              providers:
                - name: 'default'
                  orgId: 1
                  folder: ''
                  type: file
                  disableDeletion: false
                  editable: true
                  options:
                    path: /var/lib/grafana/dashboards
            EOF
        )
      }
    }

    # 9.3. Injeta o arquivo JSON do dashboard na pasta monitorada
    volume {
      name       = "grafana-dashboards-json"
      mount_path = "/var/lib/grafana/dashboards"
      read_only  = true

      secret = {
        "node-exporter.json" = filebase64("${path.module}/dashboards/node-exporter.json")
      }
    }
  }
}