# Remote state in Azure Blob Storage, next to the platform stack's and under a
# key of its own.
#
# Partial on purpose: `storage_account_name` is missing and has to be supplied
# at init, because this repository is public and the account name is not.
#
#   terraform init -backend-config="storage_account_name=..."
#
# `use_azuread_auth` is what makes the backend authenticate with the federated
# OIDC identity instead of trying to fetch a storage account shared key, which
# a workload identity cannot do, and which fails with an error that reads like a
# missing role assignment.

terraform {
  backend "azurerm" {
    resource_group_name = "rg-mapineda48-shared"
    container_name      = "tfstate"
    key                 = "clavis/edge.tfstate"
    use_azuread_auth    = true
  }
}
