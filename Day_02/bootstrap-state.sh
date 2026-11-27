#!/usr/bin/env bash
#
# bootstrap-state.sh - create the Azure Storage Account that holds Terraform state.
#
# Runs steps 1-4 of REMOTE-STATE.md: resource group, storage account, blob
# versioning / soft delete, and the state container. Writes a backend.hcl you
# can pass to `terraform init -backend-config=backend.hcl`.
#
# Safe to re-run: every step checks whether the resource already exists, so a
# second run reports what is there instead of failing or recreating it.
#
# Usage:
#   ./bootstrap-state.sh                       # create with defaults
#   ./bootstrap-state.sh --dry-run             # print what would run, change nothing
#   LOCATION=eastus ./bootstrap-state.sh       # override any setting below
#   SP_APP_ID=<appId> ./bootstrap-state.sh     # also grant the SP blob data access
#
# Settings (environment variables, all optional):
#   LOCATION        Azure region                  (default: canadacentral)
#   RG_NAME         resource group for state      (default: rg-terraform-state)
#   SA_NAME         storage account name          (default: generated, then reused)
#   CONTAINER_NAME  blob container                (default: tfstate)
#   STATE_KEY       state blob name               (default: day02.terraform.tfstate)
#   SKU             replication                   (default: Standard_LRS)
#   SP_APP_ID       service principal appId to grant Storage Blob Data Contributor
#   RESOURCE_LOCK   set to 1 to add a CanNotDelete lock on the account

set -euo pipefail

# --- settings ---------------------------------------------------------------

LOCATION="${LOCATION:-canadacentral}"
RG_NAME="${RG_NAME:-rg-terraform-state}"
CONTAINER_NAME="${CONTAINER_NAME:-tfstate}"
STATE_KEY="${STATE_KEY:-day02.terraform.tfstate}"
SKU="${SKU:-Standard_LRS}"
SP_APP_ID="${SP_APP_ID:-}"
RESOURCE_LOCK="${RESOURCE_LOCK:-0}"
DRY_RUN=0

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKEND_FILE="$SCRIPT_DIR/backend.hcl"

# --- output helpers ---------------------------------------------------------

if [[ -t 1 ]]; then
    C_RESET=$'\033[0m'; C_INFO=$'\033[36m'; C_OK=$'\033[32m'
    C_WARN=$'\033[33m'; C_ERR=$'\033[31m'
else
    C_RESET=''; C_INFO=''; C_OK=''; C_WARN=''; C_ERR=''
fi

step()  { printf '\n%s==> %s%s\n' "$C_INFO" "$*" "$C_RESET"; }
ok()    { printf '%s  OK%s %s\n'  "$C_OK"   "$C_RESET" "$*"; }
skip()  { printf '%s  --%s %s\n'  "$C_WARN" "$C_RESET" "$*"; }
die()   { printf '%sError:%s %s\n' "$C_ERR" "$C_RESET" "$*" >&2; exit 1; }

# Runs a command, or prints it when --dry-run is set.
run() {
    if (( DRY_RUN )); then
        printf '  [dry-run] %s\n' "$*"
        return 0
    fi
    "$@"
}

# --- arguments --------------------------------------------------------------

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)  DRY_RUN=1 ;;
        -h|--help)  sed -n '2,26p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)          die "Unknown argument: $1 (try --help)" ;;
    esac
    shift
done

# --- preflight --------------------------------------------------------------

step 'Checking prerequisites'

command -v az >/dev/null 2>&1 || die 'Azure CLI not found. Install it, then run: az login'

if ! az account show >/dev/null 2>&1; then
    die 'Not signed in to Azure. Run: az login'
fi

SUBSCRIPTION_ID="$(az account show --query id --output tsv)"
SUBSCRIPTION_NAME="$(az account show --query name --output tsv)"
ok "Subscription: $SUBSCRIPTION_NAME ($SUBSCRIPTION_ID)"

# --- storage account name ---------------------------------------------------
#
# The name must be globally unique across all of Azure, 3-24 characters,
# lowercase letters and digits only. Reuse the name from a previous run if
# backend.hcl is already present, so re-running does not orphan an account.

if [[ -z "${SA_NAME:-}" ]] && [[ -f "$BACKEND_FILE" ]]; then
    SA_NAME="$(grep -E '^\s*storage_account_name' "$BACKEND_FILE" | cut -d '"' -f 2 || true)"
    [[ -n "$SA_NAME" ]] && ok "Reusing storage account name from backend.hcl: $SA_NAME"
fi

if [[ -z "${SA_NAME:-}" ]]; then
    if command -v openssl >/dev/null 2>&1; then
        SUFFIX="$(openssl rand -hex 4)"
    else
        SUFFIX="$(printf '%04x%04x' "$RANDOM" "$RANDOM")"
    fi
    SA_NAME="sttfstate${SUFFIX}"
    ok "Generated storage account name: $SA_NAME"
fi

if [[ ! "$SA_NAME" =~ ^[a-z0-9]{3,24}$ ]]; then
    die "Invalid storage account name '$SA_NAME': 3-24 lowercase letters and digits only."
fi

# --- resource group ---------------------------------------------------------

step "Resource group: $RG_NAME"

if [[ "$(az group exists --name "$RG_NAME")" == 'true' ]]; then
    skip "Already exists"
else
    run az group create \
        --name "$RG_NAME" \
        --location "$LOCATION" \
        --output none
    ok "Created in $LOCATION"
fi

# --- storage account --------------------------------------------------------

step "Storage account: $SA_NAME"

if az storage account show --name "$SA_NAME" --resource-group "$RG_NAME" >/dev/null 2>&1; then
    skip "Already exists"
else
    # Fail early with a clear message if the global name is taken, rather than
    # letting `az storage account create` surface it as a generic error.
    if (( ! DRY_RUN )); then
        AVAILABLE="$(az storage account check-name --name "$SA_NAME" --query nameAvailable --output tsv)"
        if [[ "$AVAILABLE" != 'true' ]]; then
            die "Storage account name '$SA_NAME' is already taken globally. Re-run with a different SA_NAME."
        fi
    fi

    run az storage account create \
        --name "$SA_NAME" \
        --resource-group "$RG_NAME" \
        --location "$LOCATION" \
        --sku "$SKU" \
        --kind StorageV2 \
        --min-tls-version TLS1_2 \
        --allow-blob-public-access false \
        --output none
    ok "Created ($SKU)"
fi

# --- versioning and soft delete ---------------------------------------------
#
# This is what makes a bad apply recoverable. Idempotent, so it runs every time.

step 'Blob versioning and soft delete'

run az storage account blob-service-properties update \
    --account-name "$SA_NAME" \
    --resource-group "$RG_NAME" \
    --enable-versioning true \
    --enable-delete-retention true \
    --delete-retention-days 30 \
    --enable-container-delete-retention true \
    --container-delete-retention-days 30 \
    --output none
ok 'Versioning on, 30-day soft delete'

# --- container --------------------------------------------------------------

step "Container: $CONTAINER_NAME"

if (( DRY_RUN )); then
    run az storage container create --name "$CONTAINER_NAME" --account-name "$SA_NAME" --auth-mode login
elif az storage container show \
        --name "$CONTAINER_NAME" \
        --account-name "$SA_NAME" \
        --auth-mode login >/dev/null 2>&1; then
    skip 'Already exists'
else
    # A freshly granted data-plane role can take a moment to propagate, so the
    # first attempt here may fail even though everything is configured right.
    if ! az storage container create \
            --name "$CONTAINER_NAME" \
            --account-name "$SA_NAME" \
            --auth-mode login \
            --output none 2>/dev/null; then
        printf '  retrying in 20s (role assignments take time to propagate)...\n'
        sleep 20
        az storage container create \
            --name "$CONTAINER_NAME" \
            --account-name "$SA_NAME" \
            --auth-mode login \
            --output none \
            || die "Could not create the container. Your signed-in identity likely needs the 'Storage Blob Data Contributor' role on $SA_NAME."
    fi
    ok 'Created'
fi

# --- service principal data-plane access ------------------------------------
#
# Contributor is a management-plane role: it can create the storage account but
# cannot read the blobs inside it. Terraform's backend needs the data-plane role
# below, or `terraform init` fails with AuthorizationPermissionMismatch.

if [[ -n "$SP_APP_ID" ]]; then
    step "Granting Storage Blob Data Contributor to $SP_APP_ID"

    SA_ID="$(az storage account show --name "$SA_NAME" --resource-group "$RG_NAME" --query id --output tsv 2>/dev/null || echo '<storage-account-id>')"

    run az role assignment create \
        --assignee "$SP_APP_ID" \
        --role 'Storage Blob Data Contributor' \
        --scope "$SA_ID" \
        --output none
    ok 'Granted (allow ~1 minute to propagate)'
else
    step 'Service principal access'
    skip "SP_APP_ID not set - skipping. The SP running Terraform needs 'Storage Blob Data Contributor' on this account."
fi

# --- optional delete lock ---------------------------------------------------

if [[ "$RESOURCE_LOCK" == '1' ]]; then
    step 'Delete lock'
    run az lock create \
        --name 'lock-tfstate' \
        --lock-type CanNotDelete \
        --resource-group "$RG_NAME" \
        --resource-name "$SA_NAME" \
        --resource-type 'Microsoft.Storage/storageAccounts' \
        --output none
    ok 'CanNotDelete lock applied'
fi

# --- backend.hcl ------------------------------------------------------------

step 'Writing backend.hcl'

if (( DRY_RUN )); then
    printf '  [dry-run] would write %s\n' "$BACKEND_FILE"
else
    cat > "$BACKEND_FILE" <<EOF
# Generated by bootstrap-state.sh on $(date -u '+%Y-%m-%d %H:%M:%S UTC')
# Use with: terraform init -backend-config=backend.hcl

resource_group_name  = "$RG_NAME"
storage_account_name = "$SA_NAME"
container_name       = "$CONTAINER_NAME"
key                  = "$STATE_KEY"
use_azuread_auth     = true
EOF
    ok "$BACKEND_FILE"
fi

# --- next steps -------------------------------------------------------------

cat <<EOF

${C_OK}Done.${C_RESET}

  Resource group    $RG_NAME
  Storage account   $SA_NAME
  Container         $CONTAINER_NAME
  State key         $STATE_KEY

Add this to the terraform block in main.tf:

  backend "azurerm" {}

Then initialize:

  terraform init -backend-config=backend.hcl

Already have local state to move up? Use:

  terraform init -backend-config=backend.hcl -migrate-state

EOF
