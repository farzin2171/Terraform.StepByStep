# Provisioning with an Azure Service Principal

How to create a service principal (SP), give it the **Contributor** role, and have
Terraform use it instead of your personal `az login` session.

Everything here was written against the stack this folder pins: Terraform `>= 1.9.0`,
azurerm provider `5.15.0`, Azure CLI `2.90.0`.

---

## Why bother?

`terraform apply` after a plain `az login` runs as **you**. That is fine on your laptop
and wrong everywhere else:

- A pipeline has no human to open a browser and complete MFA.
- Your account almost certainly has broader rights than the config needs.
- When you leave the team or your password rotates, the automation breaks.

A service principal is a non-human identity: an app registration in Microsoft Entra ID
plus a credential, scoped to exactly the subscription or resource group it should touch.

> **Terminology.** "Service principal" is the Entra ID object. Terraform and the Azure CLI
> call its identifier `appId` / `client_id`, and its secret `password` / `client_secret`.
> Same thing under three names.

---

## Step 0 — Pick the subscription

```bash
az login
az account list --output table
az account set --subscription "<SUBSCRIPTION_NAME_OR_ID>"
az account show --query "{name:name, id:id, tenant:tenantId}" --output table
```

Note the **subscription id** and **tenant id** — you need both later.

To create the SP you need `Owner` or `User Access Administrator` on the scope; to create
the app registration you need the `Application Developer` Entra role (or be a tenant admin).
If either fails with `AuthorizationFailed` / `Insufficient privileges`, you need someone
with those rights to run Step 1 for you and hand you the four values.

---

## Step 1 — Create the service principal with the Contributor role

One command creates the app registration, generates a secret, and makes the role assignment:

```bash
az ad sp create-for-rbac \
  --name "sp-terraform-stepbystep" \
  --role "Contributor" \
  --scopes "/subscriptions/<SUBSCRIPTION_ID>"
```

Output — **this is the only time the password is ever shown**:

```json
{
  "appId": "00000000-0000-0000-0000-000000000000",
  "displayName": "sp-terraform-stepbystep",
  "password": "<THE SECRET>",
  "tenant": "11111111-1111-1111-1111-111111111111"
}
```

| Output field  | Terraform / env var   |
| ------------- | --------------------- |
| `appId`       | `ARM_CLIENT_ID`       |
| `password`    | `ARM_CLIENT_SECRET`   |
| `tenant`      | `ARM_TENANT_ID`       |
| (from Step 0) | `ARM_SUBSCRIPTION_ID` |

Lost the password? You cannot read it back — reset it (see [Rotating the secret](#rotating-the-secret)).

### About the scope

`--scopes` is what Contributor applies to. Subscription scope is used above because
[main.tf](main.tf) **creates the resource group itself** — you cannot create a resource
group from inside a scope that does not exist yet.

If the resource group already exists, scope down. Least privilege is the whole point:

```bash
az ad sp create-for-rbac \
  --name "sp-terraform-stepbystep" \
  --role "Contributor" \
  --scopes "/subscriptions/<SUBSCRIPTION_ID>/resourceGroups/sample-resources"
```

### What Contributor can and cannot do

Contributor can create, change, and **delete** every resource in its scope. It deliberately
**cannot** assign roles or modify access — that needs `User Access Administrator` or
`Owner`. So a config that includes an `azurerm_role_assignment` will fail under a plain
Contributor SP. Add that role separately, and only if you actually need it:

```bash
az role assignment create \
  --assignee "<APP_ID>" \
  --role "User Access Administrator" \
  --scope "/subscriptions/<SUBSCRIPTION_ID>"
```

### Verify the assignment

```bash
az role assignment list --assignee "<APP_ID>" --all --output table
```

Role assignments propagate through Entra ID. A `terraform apply` within ~30 seconds of
creating the SP can still fail with an authorization error — wait and retry before you
start debugging.

---

## Step 2 — Give the credentials to Terraform

The azurerm provider reads four `ARM_*` environment variables. **Prefer this over putting
values in `.tf` files** — nothing lands on disk, nothing can be committed.

**PowerShell** (your shell):

```powershell
$env:ARM_CLIENT_ID       = "<APP_ID>"
$env:ARM_CLIENT_SECRET   = "<THE SECRET>"
$env:ARM_TENANT_ID       = "<TENANT_ID>"
$env:ARM_SUBSCRIPTION_ID = "<SUBSCRIPTION_ID>"
```

These last only for the current terminal session — reopen the terminal and you set them
again. For something durable, use a secret manager or your CI system's secret store, not
`[Environment]::SetEnvironmentVariable(...)`, which writes the secret into your user
registry in plain text.

**bash / Git Bash:**

```bash
export ARM_CLIENT_ID="<APP_ID>"
export ARM_CLIENT_SECRET="<THE SECRET>"
export ARM_TENANT_ID="<TENANT_ID>"
export ARM_SUBSCRIPTION_ID="<SUBSCRIPTION_ID>"
```

`main.tf` needs **no change at all** — the provider block stays exactly as it is:

```hcl
provider "azurerm" {
  features {}
}
```

> **Note on `subscription_id`:** azurerm v4 and later require it explicitly.
> `ARM_SUBSCRIPTION_ID` satisfies that requirement. If you skip it you will get
> `subscription_id is a required provider property`.

### The alternative: arguments in the provider block

You *can* configure the provider directly. It is more explicit, and it is how most
tutorials show it:

```hcl
variable "client_id" { type = string }
variable "client_secret" {
  type      = string
  sensitive = true # keeps it out of CLI output; does NOT encrypt it in state
}
variable "tenant_id" { type = string }
variable "subscription_id" { type = string }

provider "azurerm" {
  features {}

  client_id       = var.client_id
  client_secret   = var.client_secret
  tenant_id       = var.tenant_id
  subscription_id = var.subscription_id
}
```

with a `terraform.tfvars` that the repo's [.gitignore](../.gitignore) already excludes
(`*.tfvars`):

```hcl
client_id       = "<APP_ID>"
client_secret   = "<THE SECRET>"
tenant_id       = "<TENANT_ID>"
subscription_id = "<SUBSCRIPTION_ID>"
```

**Never hardcode the secret directly in `main.tf`.** `main.tf` is committed; `*.tfvars` is
not. Even so, environment variables stay the safer default.

---

## Step 3 — Provision

```bash
cd Day_01
terraform init
terraform plan
terraform apply
```

To confirm Terraform is really running as the SP rather than your user, add a temporary
output:

```hcl
data "azurerm_client_config" "current" {}

output "running_as" {
  value = data.azurerm_client_config.current.client_id
}
```

`terraform apply` should print the SP's `appId`. (`az account show` will not tell you this
— the Azure CLI keeps its own separate login, and Terraform is not using it once the
`ARM_*` variables are set.)

Tear down when you are finished experimenting — Contributor can delete, and the SP's own
resource group is not protected from it:

```bash
terraform destroy
```

---

## Security notes worth taking seriously

**State files contain secrets in plaintext.** `terraform.tfstate` holds every attribute of
every resource, including storage account access keys. The repo `.gitignore` excludes
`*.tfstate`, which is why local state is survivable for learning — but the moment this is
real, move state to a remote backend (the `azurerm` backend, on a storage account with
versioning and locking) rather than passing `.tfstate` around.

**Client secrets expire.** `az ad sp create-for-rbac` issues one valid for 1 year by
default. A pipeline that worked for months and suddenly returns
`AADSTS7000215: Invalid client secret` has simply expired.

**Client secrets are the weakest option.** For anything running in GitHub Actions or Azure
DevOps, use **OIDC / workload identity federation** instead — the pipeline exchanges a
short-lived token for Azure access, and there is no long-lived secret to leak or rotate:

```hcl
provider "azurerm" {
  features {}
  use_oidc = true
}
```

For a VM, App Service, or container running in Azure, use a **managed identity**
(`use_msi = true`) — no credential at all.

---

## Rotating the secret

```bash
az ad sp credential reset --id "<APP_ID>" --years 1
```

This **invalidates the old password immediately** and prints a new one. Update
`ARM_CLIENT_SECRET` everywhere it is used, or everything using the old value breaks at once.

---

## Cleanup

Delete the SP (this removes its role assignments with it):

```bash
az ad sp delete --id "<APP_ID>"
```

Or drop a single role assignment while keeping the identity:

```bash
az role assignment delete \
  --assignee "<APP_ID>" \
  --role "Contributor" \
  --scope "/subscriptions/<SUBSCRIPTION_ID>"
```

---

## Troubleshooting

| Error | Cause |
| ----- | ----- |
| `subscription_id is a required provider property` | `ARM_SUBSCRIPTION_ID` not set (required since azurerm v4). |
| `AADSTS7000215: Invalid client secret provided` | Wrong or expired `ARM_CLIENT_SECRET`. PowerShell note: a secret containing `$` inside **double** quotes gets mangled — use single quotes. |
| `AuthorizationFailed` on apply, right after creating the SP | Role assignment has not propagated yet. Wait ~1 minute. |
| `AuthorizationFailed` consistently | Contributor was scoped to a resource group, but the config creates the resource group. Scope to the subscription. |
| `Insufficient privileges to complete the operation` on `create-for-rbac` | Your own account cannot create app registrations or role assignments. |
| Terraform still acts as your user | The `ARM_*` variables are set in a different terminal than the one running Terraform. |
| `StorageAccountAlreadyTaken` | Storage account names are globally unique across all of Azure — change the name in `main.tf`. |

---

## Reference

- [Azure Provider: authenticating using a service principal and client secret](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/guides/service_principal_client_secret)
- [Azure Provider: authenticating using OIDC](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/guides/service_principal_oidc)
- [Azure built-in roles](https://learn.microsoft.com/azure/role-based-access-control/built-in-roles)
- [`az ad sp create-for-rbac`](https://learn.microsoft.com/cli/azure/ad/sp#az-ad-sp-create-for-rbac)
