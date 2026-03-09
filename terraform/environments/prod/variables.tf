variable "aws_region"           { type = string; default = "us-east-1" }
variable "environment"          { type = string; default = "prod" }
variable "vpc_cidr"             { type = string; default = "10.10.0.0/16" }
variable "private_subnet_cidrs" { type = list(string); default = ["10.10.1.0/24","10.10.2.0/24","10.10.3.0/24"] }
variable "public_subnet_cidrs"  { type = list(string); default = ["10.10.101.0/24","10.10.102.0/24","10.10.103.0/24"] }
