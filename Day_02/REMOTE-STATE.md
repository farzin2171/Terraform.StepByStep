# Remote State: an Azure Storage Account for `terraform.tfstate`

Azure CLI commands to create the storage account that holds Terraform state, and the
backend configuration that points Terraform at it.

Written against Terraform `>= 1.9.0`, azurerm provider `5.15.0`, Azure CLI `2.90.0`.
Service principal setup is in [Day_01/SERVICE-PRINCIPAL.md](../Day_01/SERVICE-PRINCIPAL.md).

---

## Why move state off your laptop

By default Terraform writes `terraform.tfstate` next to your `.tf` files. That is fine for
Day 1 and unworkable past it:

- **It is not shared.** A teammate running `terraform apply` has no state, so Terraform
  tries to create everything again.
- **It is not locked.** Two applies at once corrupt state.
- **It is not backed up.** Lose the file and Terraform forgets everything it manages — the
  resources stay in Azure, orphaned, and you reconcile by hand.
- **It holds secrets in plaintext.** Storage account keys, admin passwords, connection
  strings. The repo `.gitignore` excludes `*.tfstate` for exactly this reason.

A remote backend fixes all four: shared location, automatic locking, versioned history,
and encryption at rest.

> **Chicken and egg.** The storage account that holds Terraform state should *not* be
> created by Terraform — it would have to store its own state somewhere. Create it once
> with the CLI, as below, and leave it alone. This is the one piece of infrastructure that
> is reasonable to click together by hand.

---

## Step 1 — Variables

Storage account names are **globally unique across all of Azure**, 3-24 characters,
lowercase letters and digits only. Add a random suffix, or the name will be taken.

**bash:**

```bash
LOCATION="canadacentral"
RG_NAME="rg-terraform-state"
SA_NAME="sttfstate$RANDOM$RANDOM"
CONTAINER_NAME="tfstate"
```

**PowerShell:**

```powershell
$Location      = "canadacentral"
$RgName        = "rg-terraform-state"
$SaName        = "sttfstate$(Get-Random -Maximum 99999)"
$ContainerName = "tfstate"
```

Write down the generated `SA_NAME` — you need it in the backend block, and it cannot be
changed afterwards.

---

## Step 2 — Resource group

Keep state infrastructure in its own resource group, separate from the resources you are
learning to deploy. You want to be able to `terraform destroy` a practice environment
without any chance of taking the state file with it.

```bash
az group create \
  --name "$RG_NAME" \
  --location "$LOCATION"
```

---

## Step 3 — Storage account

```bash
az storage account create \
  --name "$SA_NAME" \
  --resource-group "$RG_NAME" \
  --location "$LOCATION" \
  --sku Standard_LRS \
  --kind StorageV2 \
  --min-tls-version TLS1_2 \
  --allow-blob-public-access false \
  --allow-shared-key-access true
```

What the flags buy you:

| Flag | Why |
| ---- | --- |
| `--sku Standard_LRS` | Cheapest redundancy. Use `Standard_GRS` or `Standard_ZRS` for production state — losing state is painful. |
| `--kind StorageV2` | Required for the features below. |
| `--min-tls-version TLS1_2` | Default on current CLI versions; set it explicitly so it survives policy drift. |
| `--allow-blob-public-access false` | State contains secrets. It must never be publicly readable. |
| `--allow-shared-key-access true` | Leave on if you authenticate with an access key. Set to `false` once you move to Azure AD auth (Step 6). |

### Enable versioning and soft delete

**Do not skip this.** This is the difference between "restore yesterday's state in 30
seconds" and "reconstruct the environment by hand."

```bash
az storage account blob-service-properties update \
  --account-name "$SA_NAME" \
  --resource-group "$RG_NAME" \
  --enable-versioning true \
  --enable-delete-retention true \
  --delete-retention-days 30 \
  --enable-container-delete-retention true \
  --container-delete-retention-days 30
```

Versioning keeps every prior copy of the state blob, so a bad apply is recoverable.

---

## Step 4 — Blob container

```bash
az storage container create \
  --name "$CONTAINER_NAME" \
  --account-name "$SA_NAME" \
  --auth-mode login
```

`--auth-mode login` uses your signed-in identity rather than fetching an account key. If it
fails with an authorization error, see the data-plane note in Step 6.

### Optional: protect the account from deletion

```bash
az lock create \
  --name "lock-tfstate" \
  --lock-type CanNotDelete \
  --resource-group "$RG_NAME" \
  --resource-name "$SA_NAME" \
  --resource-type "Microsoft.Storage/storageAccounts"
```

---

## Step 5 — Point Terraform at it

Add a `backend` block inside the `terraform` block in `main.tf`:

```hcl
terraform {
  required_version = ">= 1.9.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "5.15.0"
    }
  }

  backend "azurerm" {
    resource_group_name  = "rg-terraform-state"
    storage_account_name = "sttfstate12345" # your generated name
    container_name       = "tfstate"
    key                  = "day02.terraform.tfstate"
  }
}
```

`key` is the blob name — the path of this configuration's state inside the container. Give
every configuration its own `key` (`day02.terraform.tfstate`, `prod/network.tfstate`), or
two configurations will overwrite each other's state.

> **Backend blocks cannot use variables.** No `var.*`, no locals, no interpolation —
> Terraform reads the backend before it evaluates anything else. Values must be literals,
> or supplied via `-backend-config` (Step 7).

Then initialize:

```bash
terraform init
```

Migrating a configuration that already has local state? Terraform detects it and offers to
copy it up:

```bash
terraform init -migrate-state
```

Answer `yes`. Afterwards, confirm the blob exists, then delete the local
`terraform.tfstate` so nobody edits the stale copy:

```bash
az storage blob list \
  --container-name "$CONTAINER_NAME" \
  --account-name "$SA_NAME" \
  --auth-mode login \
  --output table
```

---

## Step 6 — Authentication

The backend needs its own credentials to read and write the blob — the provider's `ARM_*`
variables do not automatically cover it. Pick one:

### Option A — Azure AD / service principal (recommended)

```hcl
backend "azurerm" {
  resource_group_name  = "rg-terraform-state"
  storage_account_name = "sttfstate12345"
  container_name       = "tfstate"
  key                  = "day02.terraform.tfstate"
  use_azuread_auth     = true
}
```

With `use_azuread_auth = true` the backend reuses the `ARM_CLIENT_ID` / `ARM_CLIENT_SECRET`
/ `ARM_TENANT_ID` / `ARM_SUBSCRIPTION_ID` variables you already set, and no storage account
key is ever handled. You can then set `--allow-shared-key-access false` on the account.

> **The gotcha that catches everyone.** The **Contributor** role from Day 1 is a
> *management-plane* role. It lets the SP create and delete storage accounts but **does not
> grant access to the blobs inside them**. Reading state will fail with
> `AuthorizationPermissionMismatch` until you also grant a *data-plane* role:

```bash
SA_ID=$(az storage account show --name "$SA_NAME" --resource-group "$RG_NAME" --query id --output tsv)

az role assignment create \
  --assignee "<APP_ID>" \
  --role "Storage Blob Data Contributor" \
  --scope "$SA_ID"
```

Grant it on the storage account, not the whole subscription. Allow a minute to propagate.

### Option B — Access key

Simpler, and what most tutorials show. The key grants full control of every blob in the
account, so treat it like a password:

```bash
export ARM_ACCESS_KEY=$(az storage account keys list \
  --resource-group "$RG_NAME" \
  --account-name "$SA_NAME" \
  --query '[0].value' \
  --output tsv)
```

PowerShell:

```powershell
$env:ARM_ACCESS_KEY = az storage account keys list `
  --resource-group $RgName `
  --account-name $SaName `
  --query "[0].value" `
  --output tsv
```

Never put the key in the backend block itself — `main.tf` is committed.

---

## Step 7 — Keeping the backend config out of the repo (optional)

Rather than hardcoding account names, put them in a gitignored `backend.hcl`:

```hcl
# backend.hcl
resource_group_name  = "rg-terraform-state"
storage_account_name = "sttfstate12345"
container_name       = "tfstate"
key                  = "day02.terraform.tfstate"
```

Leave the block empty in `main.tf`:

```hcl
backend "azurerm" {}
```

and pass the file at init time:

```bash
terraform init -backend-config=backend.hcl
```

This is also how one configuration targets several environments — one `.hcl` per
environment.

---

## State locking

The azurerm backend locks automatically using a **blob lease**. No extra infrastructure is
needed (unlike AWS, where you add a DynamoDB table). A second `terraform apply` against the
same state waits instead of corrupting it.

If a run is killed mid-apply the lease can stay held, and the next run reports
`Error acquiring the state lock`. Break it with the lock ID from the error message:

```bash
terraform force-unlock <LOCK_ID>
```

Only do this once you are certain no other apply is actually running.

---

## Useful operations

```bash
# What is Terraform tracking?
terraform state list

# Inspect one resource (prints secrets - careful on a shared screen)
terraform state show azurerm_resource_group.sampleResourceGroup

# Download a copy of remote state
terraform state pull > backup.tfstate

# List prior versions of the state blob
az storage blob list \
  --container-name tfstate \
  --account-name "$SA_NAME" \
  --include v \
  --auth-mode login \
  --output table
```

---

## Troubleshooting

| Error | Cause |
| ----- | ----- |
| `storage account name is already taken` | The name is not globally unique. Add a random suffix. |
| `AuthorizationPermissionMismatch` on init | SP has Contributor but not **Storage Blob Data Contributor** on the account. See Step 6. |
| `Error acquiring the state lock` | A previous run left the blob lease held. `terraform force-unlock <ID>`. |
| `Backend configuration changed` | The backend block differs from `.terraform/terraform.tfstate`. Re-run `terraform init -reconfigure` (discards the recorded backend) or `-migrate-state` (copies state across). |
| `Variables not allowed` in the backend block | Backends cannot use `var.*`. Use `-backend-config`. |
| `KeyBasedAuthenticationNotPermitted` | `--allow-shared-key-access false` is set, but you are using `ARM_ACCESS_KEY`. Switch to `use_azuread_auth = true`. |
| State looks empty after switching | Different `key`, or a different container. Each `key` is a separate state file. |

---

## Reference

- [azurerm backend](https://developer.hashicorp.com/terraform/language/backend/azurerm)
- [`az storage account create`](https://learn.microsoft.com/cli/azure/storage/account#az-storage-account-create)
- [Blob versioning](https://learn.microsoft.com/azure/storage/blobs/versioning-overview)
- [Azure built-in roles for storage](https://learn.microsoft.com/azure/role-based-access-control/built-in-roles#storage)
