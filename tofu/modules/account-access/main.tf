terraform {
  required_providers {
    aws = {
      source = "hashicorp/aws"
    }
  }
}

# Needs management's provider: the application is management's, against Identity Center's instance
data "aws_ssoadmin_instances" "this" {}

data "aws_accountaccess_application" "this" {
  identity_center_instance_arn = one(data.aws_ssoadmin_instances.this.arns)
}

output "application" {
  description = "Account access manager's application, as a trust's aws:SourceArn and aws:SourceAccount."
  value = {
    arn     = data.aws_accountaccess_application.this.arn
    account = split(":", data.aws_accountaccess_application.this.arn)[4]
  }
}
