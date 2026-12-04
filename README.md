# ☁️ Azure Terraform Docker Lab (`aztd-lab`)

Provisionamento automatizado de uma arquitetura de observabilidade na Azure utilizando **Terraform**, **Python (`cloud-init`)**, **Prometheus**, **Node Exporter** e **Grafana**, com isolamento de rede privada e **Observability as Code** (*Grafana Provisioning*).

<br>

## Arquitetura da Solução

A infraestrutura provisiona uma rede virtual segmentada (`VNet`) composta por duas sub-redes e dois blocos principais:

1. **VM Linux (Ubuntu) + Node Exporter:**
   * Provisionada com IP público e **Network Security Group (NSG)** liberando apenas a porta `22` (SSH) para acesso externo.
   * A porta `9100` (métricas) permanece bloqueada para a internet e acessível exclusivamente pela sub-rede interna dos containers.
   * No primeiro boot, o `cloud-init` executa o script `scripts/setup_vm.py` para baixar, configurar e registrar o **Node Exporter** como serviço `systemd`.

2. **Azure Container Instance (ACI) Privado:**
   * Alocado em uma sub-rede dedicada com delegação para `Microsoft.ContainerInstance/containerGroups` e `ip_address_type = "Private"` (sem IP público).
   * Executa dois containers compartilhando a mesma rede local (`localhost`):
     * **Prometheus (`quay.io/prometheus/prometheus:latest`):** Porta `9090`, configurado automaticamente via `prometheus.yml` injetado como volume secreto para realizar o *scrape* da VM a cada 15 segundos.
     * **Grafana (`grafana/grafana:latest`):** Porta `3000`, provisionado automaticamente na inicialização com o *Data Source* do Prometheus e o dashboard de métricas da VM prontos para uso.

<br>

## Decisões Técnicas e Segurança

* **Segurança e FinOps (Jump Host):** Em vez de expor o Grafana na internet ou arcar com custos de serviços gerenciados como Azure Bastion, o acesso à interface web ocorre exclusivamente via túnel SSH criptografado (`ssh -L`) usando a VM como ponte.
* **Observability as Code (Grafana Provisioning):** Os arquivos `datasource.yml`, `dashboard.yml` e `dashboards/node-exporter.json` são injetados diretamente nos volumes do container via Terraform (`base64encode` / `filebase64`), eliminando qualquer configuração manual na interface após o `apply`.
* **Autenticação exclusiva por Chave RSA (4096 bits):** O login por senha na VM está desabilitado (`disable_password_authentication = true`). O uso de chaves RSA de 4096 bits bloqueia ataques de força bruta na porta `22` e garante compatibilidade com ferramentas do ecossistema Azure.
* **Resiliência de Imagens (Quay.io):** O Prometheus é puxado do espelho oficial no Quay.io para reduzir a dependência do Docker Hub (`index.docker.io`) e mitigar falhas de *Rate Limit* (HTTP 429) em IPs compartilhados da Azure.

<br>

## Estrutura do Projeto

```text
.
├── main.tf                       # Recursos de rede, NSG, VM, cloud-init e ACI
├── providers.tf                  # Configuração do provider azurerm
├── variables.tf                  # Variáveis de entrada e prefixo do ambiente
├── outputs.tf                    # IPs gerados e comando pronto do túnel SSH
├── dashboards/
│   └── node-exporter.json        # Dashboard provisionado automaticamente no Grafana
└── scripts/
    └── setup_vm.py               # Script Python de bootstrap do Node Exporter
```

<br>

## Pré-requisitos

* [Terraform](https://developer.hashicorp.com/terraform/downloads) instalado.
* [Azure CLI](https://learn.microsoft.com/pt-br/cli/azure/install-azure-cli) autenticado (`az login`).
* Provedor `Microsoft.ContainerInstance` registrado na assinatura da Azure:
  ```bash
  az provider register --namespace Microsoft.ContainerInstance
  ```
* Par de chaves SSH **RSA de 4096 bits** disponível localmente (`~/.ssh/id_rsa` e `~/.ssh/id_rsa.pub`). Caso ainda não possua:
  ```bash
  ssh-keygen -t rsa -b 4096 -f ~/.ssh/id_rsa
  ```
  > **Recomendação:** Defina uma *passphrase* ao gerar sua chave privada para proteger o acesso caso o arquivo `id_rsa` seja comprometido.

---

## Como Executar

### 1. Provisionar a infraestrutura
```bash
terraform init
terraform validate
terraform apply
```
Confirme digitando `yes`. Ao concluir, o Terraform exibirá nos `Outputs` o comando exato para abrir o túnel SSH.

*(Nota: Caso o download da imagem do Grafana falhe por Rate Limit do Docker Hub devido ao IP compartilhado do datacenter, execute `terraform apply` novamente para realocar o container em outro host).*

### 2. Abrir o túnel SSH para o Grafana
Copie e execute o comando exibido na saída `grafana_tunnel_command`:
```bash
ssh -L 3000:<IP_PRIVADO_ACI>:3000 azureuser@<IP_PUBLICO_VM>
```
Mantenha esse terminal aberto enquanto estiver utilizando o painel.

### 3. Acessar o Dashboard
1. Abra `http://localhost:3000` no navegador.
2. Faça login com as credenciais padrão do laboratório (`admin` / `admin`).
3. Acesse **Dashboards** no menu lateral e abra o painel **VM Linux - Node Exporter** (já conectado ao Prometheus e exibindo CPU, Memória RAM, Disco e Load Average).

### 4. Encerrar o ambiente (evitar custos)
```bash
terraform destroy
```

<br>

## Recomendações para Produção

Este repositório foi estruturado para laboratório e demonstração arquitetural. Antes de adaptá-lo para um ambiente produtivo:

* **Proteção da Chave RSA:** Mantenha a autenticação por senha desativada na VM e utilize uma chave RSA de 4096 bits protegida com *passphrase*.
* **Restrição de Origem no NSG:** Altere a regra da porta `22` de `*` (qualquer IP) para o IP fixo da sua rede/VPN corporativa, ou substitua o acesso SSH direto pelo **Azure Bastion**.
* **Gestão de Credenciais:** Remova usuário e senha padrão do Grafana (`admin`/`admin`) do `main.tf`, injetando-os via variáveis sensíveis (`TF_VAR_...`) ou **Azure Key Vault**.
* **Registry Privado (ACR):** Espelhe as imagens do Prometheus e do Grafana em um **Azure Container Registry (ACR)** privado para eliminar dependências externas e riscos de *Rate Limit*.
