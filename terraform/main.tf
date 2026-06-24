terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    time = {
      source  = "hashicorp/time"
      version = "~> 0.11"
    }
  }
  backend "s3" {}
}

provider "aws" {
  region = var.aws_region
}

variable "aws_region" {
  description = "AWS region"
  type        = string
  default     = "us-east-1"
}

variable "project_name" {
  description = "Project name used for resource naming and S3 key prefix"
  type        = string
}

variable "tf_state_bucket" {
  description = "S3 bucket used for Terraform state and Lambda zip artifact"
  type        = string
}

# IAM role for the Lambda function
resource "aws_iam_role" "lambda_exec" {
  name = "${var.project_name}-lambda-exec-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Principal = {
          Service = "lambda.amazonaws.com"
        }
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "lambda_basic" {
  role       = aws_iam_role.lambda_exec.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

# Lambda function - zip loaded from S3
resource "aws_lambda_function" "app" {
  function_name = "${var.project_name}-app"
  role          = aws_iam_role.lambda_exec.arn
  handler       = "lambda_handler.handler"
  runtime       = "python3.11"
  timeout       = 30
  memory_size   = 256

  s3_bucket = var.tf_state_bucket
  s3_key    = "${var.project_name}/lambda.zip"

  environment {
    variables = {
      APP_ENV = "production"
    }
  }

  depends_on = [aws_iam_role_policy_attachment.lambda_basic]
}

# Lambda Function URL - public, no auth
resource "aws_lambda_function_url" "function_url" {
  function_name      = aws_lambda_function.app.function_name
  authorization_type = "NONE"

  cors {
    allow_credentials = false
    allow_origins     = ["*"]
    allow_methods     = ["*"]
    allow_headers     = ["*"]
    max_age           = 86400
  }
}

# Permission allowing public invocation via the Function URL.
# For authorization_type = "NONE" with principal = "*", the policy must have
# NO source_arn. Any source_arn injects an ArnLike condition into the
# resource-based policy; HTTP requests via a Function URL carry no SourceArn
# in their invocation context, so they can never satisfy that condition and
# AWS returns 403 on every call.
#
# ignore_changes[source_arn] prevents Terraform from destroy/recreating this
# permission on every apply. The destroy/recreate cycle leaves a propagation
# gap during which the Function URL has no valid grant, which (combined with
# eventual-consistency lag) is what made the post-deploy health check 403.
#
# NOTE: if the live permission currently carries a source_arn, clear it ONCE
# before this ignore_changes takes effect:
#   aws lambda remove-permission \
#     --function-name <project_name>-app \
#     --statement-id FunctionURLAllowPublicAccess
# then re-run the deploy.
resource "aws_lambda_permission" "function_url_public" {
  statement_id           = "FunctionURLAllowPublicAccess"
  action                 = "lambda:InvokeFunctionUrl"
  function_name          = aws_lambda_function.app.function_name
  principal              = "*"
  function_url_auth_type = "NONE"

  lifecycle {
    ignore_changes = [source_arn]
  }

  depends_on = [aws_lambda_function_url.function_url]
}

# Give the resource-based policy time to propagate to the Function URL
# invocation path before the workflow verifies the endpoint. IAM policy
# propagation is eventually consistent and can lag past apply completion.
resource "time_sleep" "wait_for_permission" {
  depends_on      = [aws_lambda_permission.function_url_public]
  create_duration = "60s"
}

output "function_url" {
  description = "Public Lambda Function URL"
  value       = aws_lambda_function_url.function_url.function_url
}

output "function_name" {
  description = "Lambda function name"
  value       = aws_lambda_function.app.function_name
}
