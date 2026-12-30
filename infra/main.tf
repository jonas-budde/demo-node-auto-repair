terraform {
  required_version = ">= 1.10"
  required_providers {
    azapi   = { source = "Azure/azapi", version = "~> 2.12" }
    azurerm = { source = "hashicorp/azurerm", version = "~> 4.0" } # only for the role assignment
  }
}

provider "azurerm" {
  features {}
  subscription_id = var.subscription_id
}

provider "azapi" {
  subscription_id = var.subscription_id
}

variable "subscription_id" { type = string }
variable "location" {
  type    = string
  default = "swedencentral"
}
variable "prefix" {
  type    = string
  default = "autorepair"
}
variable "work_nodes" {
  type    = number
  default = 3
}
variable "node_vm_size" {
  type    = string
  default = "Standard_D2ads_v7"
}

data "azapi_client_config" "current" {}

resource "azapi_resource" "rg" {
  type                   = "Microsoft.Resources/resourceGroups@2024-03-01"
  name                   = "${var.prefix}-rg"
  location               = var.location
  parent_id              = "/subscriptions/${data.azapi_client_config.current.subscription_id}"
  response_export_values = []
}

resource "azapi_resource" "law" {
  type      = "Microsoft.OperationalInsights/workspaces@2023-09-01"
  name      = "${var.prefix}-law"
  location  = var.location
  parent_id = azapi_resource.rg.id
  body = {
    properties = {
      retentionInDays = 30
      sku             = { name = "PerGB2018" }
    }
  }
  response_export_values = []
}

# Auto-repair is on by default, nothing to enable. The cluster has a small system pool
# (hosts the prober, never broken) and a "work" pool with the nodes that get sabotaged.
module "aks" {
  source  = "Azure/avm-res-containerservice-managedcluster/azurerm"
  version = "0.9.0"

  name             = "${var.prefix}-aks"
  location         = var.location
  parent_id        = azapi_resource.rg.id
  dns_prefix       = var.prefix
  enable_telemetry = false

  sku = {
    tier = "Free"
    name = "Base"
  }

  managed_identities = {
    system_assigned = true
  }

  aad_profile = {
    managed           = true
    enable_azure_rbac = true
    tenant_id         = data.azapi_client_config.current.tenant_id
  }

  addon_profile_oms_agent = {
    enabled = true
    config = {
      log_analytics_workspace_resource_id = azapi_resource.law.id
      use_aad_auth                        = true
    }
  }

  network_profile = {
    network_plugin = "azure"
  }

  default_agent_pool = {
    name     = "system"
    count_of = 1
    vm_size  = var.node_vm_size
    os_sku   = "Ubuntu"
  }

  agent_pools = {
    work = {
      name        = "work"
      count_of    = var.work_nodes
      vm_size     = var.node_vm_size
      os_sku      = "Ubuntu"
      mode        = "User"
      node_labels = { pool = "work" }
    }
  }
}

resource "azurerm_role_assignment" "cluster_admin" {
  scope                = module.aks.resource_id
  role_definition_name = "Azure Kubernetes Service RBAC Cluster Admin"
  principal_id         = data.azapi_client_config.current.object_id
}

# The OMS agent with AAD auth only ingests data through a data collection rule.
# The AVM module does not create one, so without this the workspace stays empty.
resource "azapi_resource" "dcr" {
  type      = "Microsoft.Insights/dataCollectionRules@2022-06-01"
  name      = "${var.prefix}-dcr"
  location  = var.location
  parent_id = azapi_resource.rg.id
  body = {
    kind = "Linux"
    properties = {
      dataSources = {
        extensions = [{
          name          = "ContainerInsightsExtension"
          extensionName = "ContainerInsights"
          streams       = ["Microsoft-KubeEvents", "Microsoft-KubePodInventory", "Microsoft-ContainerLogV2"]
          extensionSettings = {
            dataCollectionSettings = {
              interval               = "1m"
              namespaceFilteringMode = "Off"
              enableContainerLogV2   = true
            }
          }
        }]
      }
      destinations = {
        logAnalytics = [{ name = "law", workspaceResourceId = azapi_resource.law.id }]
      }
      dataFlows = [{
        streams      = ["Microsoft-KubeEvents", "Microsoft-KubePodInventory", "Microsoft-ContainerLogV2"]
        destinations = ["law"]
      }]
    }
  }
  response_export_values = []
}

resource "azapi_resource" "dcr_association" {
  type      = "Microsoft.Insights/dataCollectionRuleAssociations@2022-06-01"
  name      = "ContainerInsightsExtension"
  parent_id = module.aks.resource_id
  body = {
    properties = { dataCollectionRuleId = azapi_resource.dcr.id }
  }
  response_export_values = []
}

# Auto-repair events (source aks-auto-repair) are not collected by Container Insights (KubeEvents),
# but the operations show up in the Activity Log of the node resource group.
# Reimage and redeploy of a node are rare enough to alert on; add an action group to get notified.
resource "azapi_resource" "repair_alert" {
  type      = "Microsoft.Insights/activityLogAlerts@2020-10-01"
  name      = "${var.prefix}-node-repair"
  location  = "global"
  parent_id = azapi_resource.rg.id
  body = {
    properties = {
      enabled     = true
      description = "A node was reimaged or redeployed by AKS auto-repair"
      scopes      = ["/subscriptions/${data.azapi_client_config.current.subscription_id}/resourceGroups/${module.aks.node_resource_group_name}"]
      condition = {
        allOf = [
          { field = "category", equals = "Administrative" },
          { field = "status", equals = "Started" },
          {
            anyOf = [
              { field = "operationName", equals = "Microsoft.Compute/virtualMachineScaleSets/virtualMachines/reimage/action" },
              { field = "operationName", equals = "Microsoft.Compute/virtualMachineScaleSets/virtualMachines/redeploy/action" },
            ]
          },
        ]
      }
      actions = { actionGroups = [] }
    }
  }
  response_export_values = []
}

output "resource_group" { value = azapi_resource.rg.name }
output "aks_name" { value = module.aks.name }
output "node_resource_group" { value = module.aks.node_resource_group_name }
