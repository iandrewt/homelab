# The approvals broker's executor, as security/aws/approvals makes it and a team's role for the broker trusts it

variable "account" {
  description = "The Approvals account's ID."
  type        = string
}

variable "region" {
  description = "Where the broker runs."
  type        = string
  default     = "ap-southeast-2"
}

output "executor" {
  description = "The executor's role, which a team's role for the broker trusts, and its function, which that trust binds it to."
  value = {
    role_name     = "executor"
    role_path     = "/broker/"
    role_arn      = "arn:aws:iam::${var.account}:role/broker/executor"
    function_name = "approvals-executor"
    function_arn  = "arn:aws:lambda:${var.region}:${var.account}:function:approvals-executor"
  }
}
