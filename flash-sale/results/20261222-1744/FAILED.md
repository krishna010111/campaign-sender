# Setup failed: terraform (EKS)

The experiments did not run. The last lines of each log are below and in *.tail.txt.

## tf.log
```
[0m[1maws_instance.redis: Creation complete after 12s [id=i-04a0d0de230d21c6f][0m
[0m[1maws_instance.postgres: Creation complete after 13s [id=i-089127d7da4d8b5a8][0m
[33m╷[0m[0m
[33m│[0m [0m[1m[33mWarning: [0m[0m[1mResource targeting is in effect[0m
[33m│[0m [0m
[33m│[0m [0m[0mYou are creating a plan with the -target option, which means that the
[33m│[0m [0mresult of this plan may not represent all of the changes requested by the
[33m│[0m [0mcurrent configuration.
[33m│[0m [0m
[33m│[0m [0mThe -target option is not for routine use, and is provided only for
[33m│[0m [0mexceptional situations such as recovering from errors or mistakes, or when
[33m│[0m [0mTerraform specifically suggests to use it as part of an error message.
[33m╵[0m[0m
[33m╷[0m[0m
[33m│[0m [0m[1m[33mWarning: [0m[0m[1mApplied changes may be incomplete[0m
[33m│[0m [0m
[33m│[0m [0m[0mThe plan was created with the -target option in effect, so some changes
[33m│[0m [0mrequested in the configuration may have been ignored and the output values
[33m│[0m [0mmay not be fully updated. Run the following command to verify that no other
[33m│[0m [0mchanges are pending:
[33m│[0m [0m    terraform plan
[33m│[0m [0m
[33m│[0m [0mNote that the -target option is not suitable for routine use, and is
[33m│[0m [0mprovided only for exceptional situations such as recovering from errors or
[33m│[0m [0mmistakes, or when Terraform specifically suggests to use it as part of an
[33m│[0m [0merror message.
[33m╵[0m[0m
[0m[1m[32m
Apply complete! Resources: 8 added, 0 changed, 0 destroyed.[0m
[0m[1m[32m
Outputs:

[0mdata_instance_ids = [
  "i-089127d7da4d8b5a8",
  "i-04a0d0de230d21c6f",
]
ecr_repository_url = "730335519137.dkr.ecr.us-east-1.amazonaws.com/shop"
postgres_ip = "172.31.87.192"
redis_ip = "172.31.88.63"
registry = "730335519137.dkr.ecr.us-east-1.amazonaws.com"
```

## tf-eks.log
```
      [32m+[0m[0m id                     = (known after apply)
      [32m+[0m[0m ip_protocol            = "tcp"
      [32m+[0m[0m region                 = "us-east-1"
      [32m+[0m[0m security_group_id      = "sg-00dcf360c51c90c05"
      [32m+[0m[0m security_group_rule_id = (known after apply)
      [32m+[0m[0m tags_all               = {
          [32m+[0m[0m "project" = "flash-sale"
        }
      [32m+[0m[0m to_port                = 8080
    }

[1mPlan:[0m [0m2 to add, 0 to change, 0 to destroy.
[0m[1maws_vpc_security_group_ingress_rule.nodeports_from_vpc: Creating...[0m[0m
[0m[1maws_vpc_security_group_ingress_rule.pods_from_vpc: Creating...[0m[0m
[31m╷[0m[0m
[31m│[0m [0m[1m[31mError: [0m[0m[1mcreating VPC Security Group Rule[0m
[31m│[0m [0m
[31m│[0m [0m[0m  with aws_vpc_security_group_ingress_rule.nodeports_from_vpc,
[31m│[0m [0m  on main.tf line 52, in resource "aws_vpc_security_group_ingress_rule" "nodeports_from_vpc":
[31m│[0m [0m  52: resource "aws_vpc_security_group_ingress_rule" "nodeports_from_vpc" [4m{[0m[0m
[31m│[0m [0m
[31m│[0m [0moperation error EC2: AuthorizeSecurityGroupIngress, https response error
[31m│[0m [0mStatusCode: 400, RequestID: f126ce76-240c-4be2-ba12-a66117f3af5c, api error
[31m│[0m [0mInvalidParameterValue: Invalid rule description. Valid descriptions are
[31m│[0m [0mstrings less than 256 characters from the following set:  a-zA-Z0-9.
[31m│[0m [0m_-:/()#,@[]+=&;{}!$*
[31m╵[0m[0m
[31m╷[0m[0m
[31m│[0m [0m[1m[31mError: [0m[0m[1mcreating VPC Security Group Rule[0m
[31m│[0m [0m
[31m│[0m [0m[0m  with aws_vpc_security_group_ingress_rule.pods_from_vpc,
[31m│[0m [0m  on main.tf line 61, in resource "aws_vpc_security_group_ingress_rule" "pods_from_vpc":
[31m│[0m [0m  61: resource "aws_vpc_security_group_ingress_rule" "pods_from_vpc" [4m{[0m[0m
[31m│[0m [0m
[31m│[0m [0moperation error EC2: AuthorizeSecurityGroupIngress, https response error
[31m│[0m [0mStatusCode: 400, RequestID: 15e775da-67b3-400e-abb7-98ad88af90da, api error
[31m│[0m [0mInvalidParameterValue: Invalid rule description. Valid descriptions are
[31m│[0m [0mstrings less than 256 characters from the following set:  a-zA-Z0-9.
[31m│[0m [0m_-:/()#,@[]+=&;{}!$*
[31m╵[0m[0m
```

## build.log
```
```
