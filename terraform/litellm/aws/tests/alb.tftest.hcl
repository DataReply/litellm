mock_provider "aws" {
  mock_data "aws_iam_policy_document" {
    defaults = {
      json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
    }
  }
}

mock_provider "random" {}

run "public_route_listing_returns_404" {
  command = plan

  variables {
    region                      = "us-east-1"
    tenant                      = "example"
    env                         = "test"
    azs                         = ["us-east-1a", "us-east-1b"]
    acm_certificate_domain_name = "litellm.example.com"
  }

  override_resource {
    target          = aws_lb_listener.https[0]
    override_during = plan
    values = {
      arn = "arn:aws:elasticloadbalancing:us-east-1:123456789012:listener/app/example/0123456789abcdef/0123456789abcdef"
    }
  }

  assert {
    condition     = aws_lb_listener_rule.block_routes.listener_arn == aws_lb_listener.https[0].arn
    error_message = "The public HTTPS listener must block route listings."
  }

  assert {
    condition     = one(one(aws_lb_listener_rule.block_routes.condition).path_pattern).values == toset(["/routes", "/routes/"])
    error_message = "Only the route listing paths must match the block rule."
  }

  assert {
    condition = (
      one(aws_lb_listener_rule.block_routes.action).type == "fixed-response" &&
      one(one(aws_lb_listener_rule.block_routes.action).fixed_response).status_code == "404"
    )
    error_message = "The load balancer must return 404 for route listings."
  }
}
