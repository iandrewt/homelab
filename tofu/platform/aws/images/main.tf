data "aws_caller_identity" "current" {}

module "github" {
  source = "../../../modules/github"
}

data "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"
}
