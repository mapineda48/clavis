# Same rule as the edge stack: exact versions, lock file committed.

terraform {
  required_version = "1.17.2"

  required_providers {
    neon = {
      source  = "kislerdm/neon"
      version = "0.18.0"
    }
  }
}
