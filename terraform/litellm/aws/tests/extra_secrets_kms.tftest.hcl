# Plan-only coverage for decrypting extra secrets encrypted with a
# customer-managed key, e.g. a secret shared from another account.

mock_provider "aws" {
  mock_data "aws_iam_policy_document" {
    defaults = {
      json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
    }
  }
}
mock_provider "random" {}

variables {
  region              = "us-east-1"
  tenant              = "acme"
  env                 = "test"
  allow_plaintext_alb = true
  azs                 = ["us-east-1a", "us-east-1b"]
}

run "no_kms_statement_by_default" {
  command = plan

  assert {
    condition     = length(data.aws_iam_policy_document.secrets_access.statement) == 1
    error_message = "Without extra KMS keys the execution role must not gain any kms:Decrypt grant."
  }
}

run "kms_keys_grant_decrypt_to_execution_role" {
  command = plan

  variables {
    backend_extra_secrets = {
      GENERIC_CLIENT_SECRET = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sso/app-clients/litellm-AbCdEf:client_secret::"
    }
    extra_secrets_kms_key_arns = ["arn:aws:kms:us-east-1:111122223333:key/1234abcd-12ab-34cd-56ef-1234567890ab"]
  }

  assert {
    condition = anytrue([
      for s in data.aws_iam_policy_document.secrets_access.statement :
      s.actions == toset(["kms:Decrypt"]) && s.resources == toset(var.extra_secrets_kms_key_arns)
    ])
    error_message = "The execution role must be able to decrypt with every configured extra-secret KMS key."
  }

  assert {
    condition = anytrue([
      for s in data.aws_iam_policy_document.secrets_access.statement :
      contains(s.resources, "arn:aws:secretsmanager:us-east-1:111122223333:secret:sso/app-clients/litellm-AbCdEf")
    ])
    error_message = "A cross-account extra secret must be readable by its bare ARN."
  }
}

run "kms_alias_is_rejected" {
  command = plan

  variables {
    extra_secrets_kms_key_arns = ["arn:aws:kms:us-east-1:111122223333:alias/shared"]
  }

  expect_failures = [var.extra_secrets_kms_key_arns]
}
