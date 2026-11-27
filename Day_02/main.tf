###############################################################################
# Day 02 - Remote state
#
# Day 01 kept terraform.tfstate on disk, next to these files. This config
# stores it in an Azure Storage Account instead, so state is shared, locked
# during an apply, versioned, and encrypted at rest.
#
# The storage account itself is NOT managed here - it was created once by
# bootstrap-state.sh. Terraform cannot create the thing that holds its own
# state. See REMOTE-STATE.md for the full walkthrough.
###############################################################################

terraform {
  required_version = ">= 1.9.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "5.15.0"
    }
  }

  #############################################################################
  # BACKEND - where state lives
  #
  # This is a "partial configuration": the block is intentionally empty and
  # the real values come from backend.hcl at init time:
  #
  #     terraform init -backend-config=backend.hcl
  #
  # Why not write the values here? backend.hcl is gitignored, so the account
  # names stay out of the repo, and one config can target several environments
  # by pointing at a different .hcl file. bootstrap-state.sh generates it.
  #
  # A plain `terraform init` will FAIL with "Backend configuration required"
  # until you pass -backend-config. That is expected.
  #
  # Note: a backend block cannot use var.* or any expression. Terraform reads
  # the backend before it evaluates anything else in the configuration, so
  # only literals or -backend-config values work here.
  #############################################################################
  backend "azurerm" {
     resource_group_name  = "rg-terraform-state"
     storage_account_name = "sttfstate3da1fb6c"
     container_name       = "tfstate"
     key                  = "demo.terraform.tfstate"
  }
}

provider "azurerm" {
  features {}
}


###############################################################################
# A resource to put in state.
#
# Deliberately a different resource group from Day 01 ("sample-resources").
# Two configurations must never manage the same resource - they would each
# record it in their own state file and fight over it on every apply.
###############################################################################
resource "azurerm_resource_group" "day02" {
  name     = "rg-day02-remote-state"
  location = "Canada Central"

  tags = {
    environment = "learning"
    day         = "02"
    managed_by  = "terraform"
  }
}


###############################################################################
# Outputs - handy for confirming where things ended up.
###############################################################################
output "resource_group_name" {
  description = "Name of the resource group created by this configuration."
  value       = azurerm_resource_group.day02.name
}

output "resource_group_id" {
  description = "Full Azure resource ID, proving the resource really exists."
  value       = azurerm_resource_group.day02.id
}
