# Partial on purpose: `storage_account_name` is missing and has to be supplied
# at init. This repository is public and the account name is not.
#
#   terraform init -backend-config="storage_account_name=..."
#
# `use_azuread_auth` authenticates the data plane with the caller's Entra
# identity, so nobody needs (or can use) an account key.

terraform {
  backend "azurerm" {
    resource_group_name = "rg-mapineda48-states"
    container_name      = "tfstate"
    key                 = "clavis/platform.tfstate"
    use_azuread_auth    = true
  }
}
