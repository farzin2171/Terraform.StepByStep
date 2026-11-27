terraform {
  required_version = ">= 1.9.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "5.15.0"
    }
  }
}

# `provider` is a TOP-LEVEL block - it does not nest inside `terraform`.
# The azurerm provider requires a `features` block, even when it is empty.
provider "azurerm" {
  features {}
}


###############################################################################
# Terraform resource dependencies
#
# Terraform builds a dependency graph before it does anything, then creates
# resources in dependency order (and destroys them in reverse order).
# Resources with no dependency between them are created in parallel.
#
# There are two ways a dependency ends up in that graph:
#
#   1. IMPLICIT  - Terraform infers it from a reference in the configuration.
#   2. EXPLICIT  - You declare it yourself with the `depends_on` meta-argument.
#
# Prefer implicit dependencies. Use `depends_on` only when a real ordering
# requirement exists that Terraform cannot see in the configuration.
###############################################################################


###############################################################################
# Resource group - the "parent" in both examples below.
###############################################################################
resource "azurerm_resource_group" "sampleResourceGroup" {
  name     = "sample-resources"
  location = "Canada Central"
}


###############################################################################
# IMPLICIT DEPENDENCY
#
# This storage account references the resource group through its address:
#
#     azurerm_resource_group.sampleResourceGroup.name
#     azurerm_resource_group.sampleResourceGroup.location
#
# Those expressions are what create the dependency. Terraform sees that it
# cannot know `name` / `location` until the resource group exists, so it:
#
#   - creates azurerm_resource_group.sampleResourceGroup FIRST,
#   - then creates this storage account,
#   - and on `terraform destroy` removes them in the reverse order.
#
# No `depends_on` is needed here, and adding one would be redundant noise.
# This is the idiomatic way to express ordering: wire resources together by
# referencing their attributes instead of hardcoding values.
#
# Anti-pattern: hardcoding `resource_group_name = "sample-resources"` would
# produce the same name but NO dependency edge, so Terraform could try to
# create the storage account before the resource group exists.
###############################################################################
resource "azurerm_storage_account" "example" {
  # Storage account names: 3-24 chars, lowercase letters and digits only
  # (no hyphens), and globally unique across all of Azure.
  name = "techtotorialstorage101"

  # Implicit dependency: these references create the graph edge.
  resource_group_name = azurerm_resource_group.sampleResourceGroup.name
  location            = azurerm_resource_group.sampleResourceGroup.location

  account_tier             = "Standard"
  account_replication_type = "GRS"

  tags = {
    environment = "staging"
  }
}


###############################################################################
# EXPLICIT DEPENDENCY  (`depends_on`)
#
# Sometimes resource B must exist after resource A, but B's configuration
# never references A - so Terraform has no way to infer the ordering.
# That hidden ordering is what `depends_on` is for. Typical cases:
#
#   - A role assignment / IAM permission must be in place before another
#     resource can use it at creation time.
#   - A resource depends on a side effect of another (a policy, a network
#     rule, a provisioner) rather than on one of its attributes.
#   - A module must run after another module completes.
#
# Rules of thumb:
#   - `depends_on` takes a LIST of resource/module addresses, NOT attributes:
#         depends_on = [azurerm_resource_group.sampleResourceGroup]   # correct
#         depends_on = [azurerm_resource_group.sampleResourceGroup.id] # wrong
#   - It accepts only static addresses - no expressions or interpolation.
#   - Terraform treats a `depends_on` target conservatively: if the dependency
#     may change, this resource is often planned for replacement, so overusing
#     it causes unnecessary churn and slows down parallel execution.
#
# The example below is commented out because the implicit reference above
# already covers this case - it is here purely to show the syntax.
###############################################################################
# resource "azurerm_storage_container" "example" {
#   name                  = "sample-container"
#   storage_account_id    = azurerm_storage_account.example.id  # implicit dependency
#   container_access_type = "private"
#
#   # Explicit dependency: forces this container to wait for the resource group
#   # even though nothing in this block references it.
#   depends_on = [
#     azurerm_resource_group.sampleResourceGroup
#   ]
# }


###############################################################################
# Inspecting the graph
#
#   terraform graph | dot -Tsvg > graph.svg   # render the dependency graph
#   terraform plan                            # shows create order in the plan
#
# Summary
#   Implicit  -> created by referencing another resource's attribute.
#                Preferred. Self-documenting and precise.
#   Explicit  -> declared with `depends_on = [ ... ]`.
#                Escape hatch for ordering Terraform cannot infer.
###############################################################################
