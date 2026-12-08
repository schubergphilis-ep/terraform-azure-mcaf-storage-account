# Upgrading Notes

This document captures required refactoring on your part when upgrading to a module version that contains breaking changes.

## Upgrading to v4.0.0

The storage account now gets its own user-assigned identity, created by the module and 1:1 with the storage account. It replaces the system-assigned identity and the `user_assigned_identities` input. A system-assigned identity only exists after the storage account is created, so it can't be granted access to a key before creation. That made it impossible to set a CMK in the create request, which Azure policies requiring CMK encryption need.

When `cmk_key` is set, the module grants this identity `Key Vault Crypto Service Encryption User` on the key, waits for the role assignment to take effect, and sets the CMK on the storage account itself.

In addition, to prevent continuous state drift when Defender for storage is enabled, the private link access for the storage data scanner is now added by default. This can be disabled by setting the `allow_storage_data_scanner_private_link_access` variable to `false`.

### Changes

- Removed the `system_assigned_identity_enabled` and `user_assigned_identities` variables and the `system_assigned_identity_id` output.
- Added the `identity` output (`id`, `principal_id`, `client_id`). The identity has the same name as the storage account.
- The `cmk_key` input is unchanged.
- `azurerm_storage_account_customer_managed_key.this` was removed. A `removed` block drops it from state without destroying it, so the account keeps its CMK during the upgrade.
- `azurerm_role_assignment.cmk` is now for the module's identity. The old assignment for the system-assigned identity is destroyed and a new one created.
- The module now also requires the `hashicorp/time` provider.
- The module now deploys the `private_link_access` for the storage scanner of the current subscription by default

The module's identity is created in `resource_group_name`, so the identity running Terraform needs permission to create managed identities there. To grant the CMK role, it also needs permission to create role assignments on the key, for example `Role Based Access Control Administrator` or `Owner`.

### Migration steps

> [!IMPORTANT]
> If the storage account already has a CMK, check its key vault URI before you upgrade. A trailing slash on the vault URI (shown as a double slash in the key URI in the Azure portal) makes the upgrade fail, and the plan doesn't warn you. See [Known issue: `IncompatibleValuesForEncryptionProperties`](#known-issue-incompatiblevaluesforencryptionproperties-when-upgrading-an-account-that-has-a-cmk).

1. Anything outside this module that used the `system_assigned_identity_id` output (for example role assignments that let the storage account access other resources) has to move to `module.<name>.identity.principal_id`. The system-assigned identity is deleted on upgrade, even without a CMK, because `system_assigned_identity_enabled` defaulted to `true`.
2. Remove `system_assigned_identity_enabled` and `user_assigned_identities` from the module call. If you passed in a user-assigned identity, grant the module's identity whatever that identity had access to.
3. Run `terraform plan`. Expect:
   - a new `azurerm_user_assigned_identity.this` and, with a CMK, a new `time_sleep.cmk_role_propagation`
   - `azurerm_role_assignment.cmk` replaced (new identity)
   - the storage account updated in place: identity changes to `UserAssigned`, and `customer_managed_key` is set
   - `azurerm_storage_account_customer_managed_key.this` removed from state, not destroyed

   If the plan wants to replace the storage account, stop.
4. If you do not have Defender for Storage enabled set the flag `allow_storage_data_scanner_private_link_access` to `false`

### Known issue: `IncompatibleValuesForEncryptionProperties` when upgrading an account that has a CMK

#### Symptom

`terraform apply` fails on `azurerm_storage_account.this`:

```text
updating Storage Account (...): performing Create: unexpected status 400 (400 Bad Request) with error:
IncompatibleValuesForEncryptionProperties: The properties 'encryption.identity, encryption.keyvaultproperties'
cannot be updated in a single operation.
```

The plan gives no warning. The only change inside `customer_managed_key` is `user_assigned_identity_id`.

#### Who is affected

You may be affected if all of these apply:

- the storage account has a CMK,
- it was applied with the AzureRM provider < 5, and
- you are on any module version before v4.0.0.

Whether you actually are depends on the key vault URI stored on the account (`keyvaulturi`). Affected accounts have a trailing slash on it (`https://<vault>.vault.azure.net/`). In the Azure portal this surfaces as a **double slash** in the key URI on the account's Encryption page (`https://<vault>.vault.azure.net//keys/<key-name>`), because the portal joins the stored vault URI and the key path. The trailing slash itself only shows in the JSON view of the resource. See [Check whether you are affected, and fix it](#check-whether-you-are-affected-and-fix-it).

#### Cause

1. Before v4.0.0 the CMK is set with `azurerm_storage_account_customer_managed_key`. Depending on how it is given the key (for example `key_vault_id` and `key_name`, as module v2.x does), azurerm 4.x sends the key vault URI with a trailing slash, and Azure stores it as sent. Later module versions (v3.x) pass `key_vault_key_id` instead, but the provider reads the URI back without the slash, so the plan shows no change and the stored value is never rewritten.
2. v4.0.0 sets the CMK inline on `azurerm_storage_account` and replaces the identity (your own, or the system-assigned one) with the module's identity. The provider changes the identity and resends the whole `encryption` object in a single request. With azurerm >= 4.58 that object contains the key vault URI **without** the trailing slash.
3. Azure rejects a request that changes `encryption.identity` and `encryption.keyvaultproperties` together. Here the URI differs only by the trailing slash.
4. Terraform can't show this. State and configuration look identical, so the plan has nothing to report.

Only a change to the CMK block makes the provider resend the encryption object. Other updates, such as tags, replay the stored value and succeed.

#### Check whether you are affected, and fix it

Before upgrading, check the key vault URI stored on the account. If it ends in a slash, rewrite it without the slash, in a change that leaves the identity as it is. You can do both in the Azure portal or with the Azure CLI.

##### Via the Azure portal

**Am I affected?** Open the storage account's **Encryption** settings. If the key URI has a double slash before `keys` (`https://<vault>.vault.azure.net//keys/<key-name>`), you are affected.

**How to fix it:**

1. In the same **Encryption** settings, save the customer-managed key again with a single slash in the key URI (`https://<vault>.vault.azure.net/keys/<key-name>`). Keep the same identity.
2. Check again that the key URI no longer has a double slash.
3. Run `terraform apply` for the v4.0.0 upgrade. With the URI already normalised, only the identity changes and the apply succeeds.

##### Via the Azure CLI

**Am I affected?** Show the key vault properties stored on the account:

```sh
az storage account show -n <account> -g <resource-group> --query encryption.keyVaultProperties
```

If `keyVaultUri` ends in `/`, you are affected and the upgrade will fail with this error:

```text
"keyVaultUri": "https://<vault>.vault.azure.net/"
```

**How to fix it:**

1. Set the key vault URI without the trailing slash. Use the `keyName` from the output above for `<key-name>`. The command only changes the URI: the identity and the key version stay as they are.

   ```sh
   az storage account update -n <account> -g <resource-group> \
     --encryption-key-source Microsoft.Keyvault \
     --encryption-key-vault https://<vault>.vault.azure.net \
     --encryption-key-name <key-name>
   ```

2. Run the `az storage account show` command again and check that `keyVaultUri` no longer ends in `/`.
3. Run `terraform apply` for the v4.0.0 upgrade. With the URI already normalised, only the identity changes and the apply succeeds.

## Upgrading to v3.0.1

The `cmk_key` object now takes the two versionless attributes of the Key Vault key, so the module can attach the CMK (data-plane URL) and
correctly scope the storage identity's role assignment (ARM resource id). The role assignment is now scoped to the **specific CMK key** (`Key Vault Crypto ServiceEncryption User` on the key — least privilege) rather than the parent Key Vault; if you relied on the storage identity having vault-wide crypto access, note this narrower scope.The v3.0.0 `key_vault_key_id` shape could not complete an apply, so this ships as a
patch.

#### Before

```hcl
cmk_key = {
  key_vault_key_id = azurerm_key_vault_key.example.versionless_id
}
```

#### After

```hcl
cmk_key = {
  resource_versionless_id = azurerm_key_vault_key.example.resource_versionless_id
  versionless_id          = azurerm_key_vault_key.example.versionless_id
}
```

## Upgrading to v3.0.0

#### Before

```hcl
module "storage_account" {
  source = "schubergphilis-ep/mcaf-storage-account/azure"

  # ...
  cmk_key = {
    key_vault_id = module.key_vault.key_vault_id
    key_name     = module.key_vault.cmkrsa_key_name
  }
}
```

#### After

```hcl
module "storage_account" {
  source = "schubergphilis-ep/mcaf-storage-account/azure"

  # ...
  cmk_key = {
    key_vault_key_id = module.key_vault.key_vault_id
  }
}
```

## Upgrading to v2.0.0

### `cmk_key_vault_id` / `cmk_key_name` variables replaced by `cmk_key`

The `cmk_key_vault_id` and `cmk_key_name` variables have been replaced by a single `cmk_key` object variable, so that attaching a Customer Managed Key no longer depends on `cmk_key_vault_id` being known at plan time (for example, when the referenced Key Vault is created in the same apply as this storage account).

#### Before

```hcl
module "storage_account" {
  source = "schubergphilis-ep/mcaf-storage-account/azure"

  # ...
  cmk_key_vault_id = module.key_vault.key_vault_id
  cmk_key_name     = module.key_vault.cmkrsa_key_name
}
```

#### After

```hcl
module "storage_account" {
  source = "schubergphilis-ep/mcaf-storage-account/azure"

  # ...
  cmk_key = {
    key_vault_id = module.key_vault.key_vault_id
    key_name     = module.key_vault.cmkrsa_key_name
  }
}
```

#### Migration steps

1. Combine your existing `cmk_key_vault_id` and `cmk_key_name` values into a single `cmk_key` object with `key_vault_id` and `key_name` attributes.
2. Remove the old `cmk_key_vault_id` and `cmk_key_name` arguments.
3. If you don't attach a Customer Managed Key, no change is needed — `cmk_key` defaults to `null`, same as before.

`enable_cmk_encryption` (controlling `queue_encryption_key_type`/`table_encryption_key_type`) is unaffected by this change.
