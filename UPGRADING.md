# Upgrading Notes

This document captures required refactoring on your part when upgrading to a module version that contains breaking changes.

## Upgrading to v4.0.0

The storage account now gets its own user-assigned identity, created by the module and 1:1 with the storage account. It replaces the system-assigned identity and the `user_assigned_identities` input. A system-assigned identity only exists after the storage account is created, so it can't be granted access to a key before creation. That made it impossible to set a CMK in the create request, which Azure policies requiring CMK encryption need.

When `cmk_key` is set, the module grants this identity `Key Vault Crypto Service Encryption User` on the key, waits for the role assignment to take effect, and sets the CMK on the storage account itself. The shape of `cmk_key` itself is unchanged.

In addition, to prevent continuous state drift when Defender for storage is enabled, the private link access for the storage data scanner is now added by default. This can be disabled by setting the `allow_storage_data_scanner_private_link_access` variable to `false`.

The module's identity is created in `resource_group_name`, so the identity running Terraform needs permission to create managed identities there. To grant the CMK role, it also needs permission to create role assignments on the key, for example `Role Based Access Control Administrator` or `Owner`.

### Migration steps

1. If you used the `system_assigned_identity_id` output elsewhere (for example, role assignments that let the storage account access other resources), move those references to the new `identity` output's `principal_id` (`module.<name>.identity.principal_id`). The system-assigned identity is removed on upgrade even without a CMK, because `system_assigned_identity_enabled` defaulted to `true`.
2. Remove `system_assigned_identity_enabled` and `user_assigned_identities` from the module call; both variables, and the `system_assigned_identity_id` output, no longer exist. If you had passed in a user-assigned identity via `user_assigned_identities`, grant the module's identity (`module.<name>.identity.principal_id`) whatever access that identity had.
3. Run `terraform init -upgrade` to pick up the module's new `hashicorp/time` provider requirement.
4. Run `terraform plan`. Expect:
   - a new `azurerm_user_assigned_identity.this` and, with a CMK, a new `time_sleep.cmk_role_propagation`
   - `azurerm_role_assignment.cmk` replaced: the old assignment for the system-assigned identity is destroyed and a new one is created for the module's identity
   - the storage account updated in place: identity changes to `UserAssigned`, and `customer_managed_key` is set
   - `azurerm_storage_account_customer_managed_key.this` removed from state, not destroyed (a `removed` block handles this, so the account keeps its CMK during the upgrade)

   If the plan wants to replace the storage account, stop. If `apply` fails with `IncompatibleValuesForEncryptionProperties`, see the next section.
5. If you do not have Defender for Storage enabled, set `allow_storage_data_scanner_private_link_access` to `false` to skip the storage data scanner's `private_link_access`, which is deployed by default otherwise.

### Fixing `IncompatibleValuesForEncryptionProperties` on an existing storage account

Applying the plan from step 4 against a storage account that **already exists** can fail with:

```text
IncompatibleValuesForEncryptionProperties: The properties 'encryption.identity, encryption.keyvaultproperties'
cannot be updated in a single operation.
```

Azure won't change which identity backs CMK encryption and which key it points to in the same request, once both
already have a value. This hits any existing account whose CMK identity is changing (system-assigned to the
module's identity, or one user-assigned identity to another) — not a brand-new account, since its
`customer_managed_key` is part of the initial create request, and not an account enabling CMK for the first time,
since neither property had a previous value to conflict with.

The fix: make the identity and key changes outside Terraform first, in separate calls, so nothing is left for
Terraform to update. Create the identity and role assignment under the name/resource group/location the module
would use, then `import` them into the module's state. Steps 1-4 can equally be done through the Portal (Managed
Identities; the Key Vault's Access control (IAM); the storage account's Identity and Encryption blades) — either
way each step is a separate operation, and running them depends on your own Azure permissions (e.g.
`Managed Identity Contributor` on the resource group, `Owner`/`Role Based Access Control Administrator` on the
key, `Contributor` on the storage account):

1. Create a user-assigned identity named like the storage account, in `resource_group_name`/`location` (skip to
   step 5 if reusing an identity you'd rather manage yourself, for example one passed via the old
   `user_assigned_identities` variable):

   ```sh
   az identity create --name <storage-account-name> --resource-group <resource-group> --location <location>
   az identity show --name <storage-account-name> --resource-group <resource-group> \
     --query "{id:id, principalId:principalId, clientId:clientId}" -o json
   ```

   Keep `id`, `principalId`, and `clientId` for the commands below.

2. Grant it `Key Vault Crypto Service Encryption User` on the key, scoped to the key, and let it propagate for a
   minute or two:

   ```sh
   az role assignment create \
     --assignee-object-id <principalId> \
     --assignee-principal-type ServicePrincipal \
     --role "Key Vault Crypto Service Encryption User" \
     --scope <key-resource-id>
   ```

   `<key-resource-id>` is the same value as `cmk_key.resource_versionless_id`.

3. Attach the identity to the storage account (only touches `identity`, not encryption):

   ```sh
   az storage account update \
     --name <storage-account-name> --resource-group <resource-group> \
     --identity-type UserAssigned --user-identity-id <identity-id>
   ```

4. Point encryption at the new identity, in a separate call. `cmk_key` is already set, so only the identity is
   changing — don't resend `--encryption-key-source`/`--encryption-key-vault`/`--encryption-key-name`, or you'll
   hit the same error:

   ```sh
   az storage account update \
     --name <storage-account-name> --resource-group <resource-group> \
     --key-vault-user-identity-id <identity-id>
   ```

   Verify:

   ```sh
   az storage account show --name <storage-account-name> --resource-group <resource-group> \
     --query "{identity:identity, encryption:encryption.keyVaultProperties}"
   ```

5. Add `import` blocks, for example in a temporary `imports.tf` next to the module call, so the module adopts the
   identity and role assignment instead of creating new ones:

   ```sh
   assignment_id=$(az role assignment list --assignee <principalId> --scope <key-resource-id> --query "[0].id" -o tsv)
   ```

   ```hcl
   import {
     to = module.<name>.azurerm_user_assigned_identity.this[0]
     id = "<identity-id>"
   }

   import {
     to = module.<name>.azurerm_role_assignment.cmk[0]
     id = "<assignment_id>"
   }
   ```

   Skip this if you'd rather keep managing the identity yourself (e.g. one provisioned centrally): set
   `var.user_assigned_identity` to its `id`/`principal_id`/`client_id` instead, and the module won't create or
   import either resource. This variable ships in v4.1.0 — on v4.0.0, import as above, or upgrade first.

6. `terraform plan` should show no changes: the `import` blocks adopt the identity/role assignment instead of
   creating them, and the account's `identity`/`customer_managed_key` already match steps 3-4. Apply, then remove
   the `import` blocks (or the temporary file).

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
