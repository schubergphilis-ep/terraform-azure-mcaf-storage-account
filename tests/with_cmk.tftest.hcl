mock_provider "azurerm" {
  # The private_link_access block validates endpoint_tenant_id as a UUID.
  mock_data "azurerm_subscription" {
    defaults = {
      subscription_id = "00000000-0000-0000-0000-000000000000"
      tenant_id       = "00000000-0000-0000-0000-000000000000"
    }
  }
}

mock_provider "time" {}

run "plans_successfully_when_key_is_not_yet_known" {
  command = plan

  module {
    source = "./tests/fixtures/with_cmk"
  }

  assert {
    condition     = output.storage_account_name == "teststorageaccount"
    error_message = "Should plan successfully even though the key ids are unknown until apply."
  }
}
