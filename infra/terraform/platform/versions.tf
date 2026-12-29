# Same rule as the edge stack: exact versions, lock file committed.

terraform {
  required_version = "1.17.2"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "4.81.0"
    }
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "5.22.0"
    }
    neon = {
      source  = "kislerdm/neon"
      version = "0.18.0"
    }
  }
}
