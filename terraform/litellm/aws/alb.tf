resource "aws_acm_certificate" "cert" {
  count             = local.tls_enabled ? 1 : 0
  domain_name       = var.acm_certificate_domain_name
  validation_method = "DNS"

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_route53_record" "cert_validation" {
  for_each = local.manage_route53 ? {
    for option in aws_acm_certificate.cert[0].domain_validation_options : option.domain_name => {
      name   = option.resource_record_name
      record = option.resource_record_value
      type   = option.resource_record_type
    }
  } : {}

  allow_overwrite = true
  zone_id         = var.route53_zone_id
  name            = each.value.name
  records         = [each.value.record]
  ttl             = 60
  type            = each.value.type
}

resource "aws_acm_certificate_validation" "cert" {
  count = local.manage_route53 ? 1 : 0

  certificate_arn         = aws_acm_certificate.cert[0].arn
  validation_record_fqdns = [for record in aws_route53_record.cert_validation : record.fqdn]
}

resource "aws_route53_record" "alb_alias" {
  for_each = local.manage_route53 ? toset(["A", "AAAA"]) : toset([])

  zone_id = var.route53_zone_id
  name    = var.acm_certificate_domain_name
  type    = each.value

  alias {
    evaluate_target_health = true
    name                   = aws_lb.this.dns_name
    zone_id                = aws_lb.this.zone_id
  }
}


resource "aws_lb" "this" {
  name               = local.name
  load_balancer_type = "application"
  internal           = false
  security_groups    = [aws_security_group.alb.id]
  subnets            = local.public_subnet_ids

  idle_timeout = 120

  lifecycle {
    precondition {
      condition     = length(local.public_subnet_ids) >= 2
      error_message = "The ALB needs at least 2 public subnets in different AZs. Set `public_subnet_ids` when using `vpc_id`, or list at least 2 `azs` when the module creates the VPC."
    }
  }

  tags = local.tags
}

locals {
  # When a domain name is provided we provision a 443 listener carrying
  # the path-routing rules and downgrade the 80 listener to a redirect.
  tls_enabled        = var.acm_certificate_domain_name != ""
  manage_route53     = local.tls_enabled && var.route53_zone_id != ""
  rules_listener_arn = local.tls_enabled ? aws_lb_listener.https[0].arn : aws_lb_listener.http.arn
}

# Target groups — one per component. IP target type because Fargate tasks
# are addressed by ENI IP, not instance.

resource "aws_lb_target_group" "gateway" {
  name        = "${local.name}-gateway"
  port        = 4000
  protocol    = "HTTP"
  target_type = "ip"
  vpc_id      = local.vpc_id

  health_check {
    path                = "/health/readiness"
    matcher             = "200-299"
    interval            = 30
    timeout             = 10
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }

  deregistration_delay = 30

  tags = local.tags
}

resource "aws_lb_target_group" "backend" {
  name        = "${local.name}-backend"
  port        = 4001
  protocol    = "HTTP"
  target_type = "ip"
  vpc_id      = local.vpc_id

  health_check {
    path                = "/health/readiness"
    matcher             = "200-299"
    interval            = 30
    timeout             = 10
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }

  deregistration_delay = 30

  tags = local.tags
}

resource "aws_lb_target_group" "ui" {
  name        = "${local.name}-ui"
  port        = 3000
  protocol    = "HTTP"
  target_type = "ip"
  vpc_id      = local.vpc_id

  health_check {
    path                = "/healthz"
    matcher             = "200-299"
    interval            = 30
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }

  deregistration_delay = 30

  tags = local.tags
}

# HTTP listener. When TLS is enabled this only serves a permanent
# 301 redirect to HTTPS; otherwise it carries the path-routing rules
# (default → backend).
resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.this.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type = local.tls_enabled ? "redirect" : "forward"

    dynamic "redirect" {
      for_each = local.tls_enabled ? [1] : []
      content {
        port        = "443"
        protocol    = "HTTPS"
        status_code = "HTTP_301"
      }
    }

    target_group_arn = local.tls_enabled ? null : aws_lb_target_group.backend.arn
  }

  # Default-deny on the HTTP-only path: TLS is the supported posture.
  # Operators must either supply an ACM cert or explicitly opt in.
  lifecycle {
    precondition {
      condition     = local.tls_enabled || var.allow_plaintext_alb
      error_message = "ALB has no HTTPS listener. Either set `acm_certificate_domain_name` to enable TLS, or set `allow_plaintext_alb = true` to opt into HTTP-only (trial / dev only)."
    }
  }

  tags = local.tags
}

# HTTPS listener. Only created when an ACM cert ARN is supplied — terminates
# TLS and carries the same default + path-routing rules.
resource "aws_lb_listener" "https" {
  count             = local.tls_enabled ? 1 : 0
  load_balancer_arn = aws_lb.this.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = local.manage_route53 ? aws_acm_certificate_validation.cert[0].certificate_arn : aws_acm_certificate.cert[0].arn

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.backend.arn
  }

  tags = local.tags
}

resource "aws_lb_listener_rule" "block_routes" {
  listener_arn = local.rules_listener_arn
  priority     = 5

  action {
    type = "fixed-response"

    fixed_response {
      content_type = "text/plain"
      status_code  = "404"
    }
  }

  condition {
    path_pattern {
      values = ["/routes", "/routes/"]
    }
  }

  tags = local.tags
}

# Landing page for IdP logout redirects. It must not live under /ui, because an
# SSO auto-redirect there would sign the user straight back in.
resource "aws_lb_listener_rule" "logged_out" {
  listener_arn = local.rules_listener_arn
  priority     = 6

  action {
    type = "fixed-response"

    fixed_response {
      content_type = "text/html"
      status_code  = "200"
      message_body = <<-EOT
        <!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Signed out - LiteLLM</title></head><body style="font-family:system-ui,sans-serif;display:flex;min-height:100vh;align-items:center;justify-content:center;margin:0"><main style="text-align:center"><h1 style="font-weight:600">You are signed out</h1><p><a href="/ui/">Sign in again</a></p></main></body></html>
      EOT
    }
  }

  condition {
    path_pattern {
      values = ["/logged-out"]
    }
  }

  tags = local.tags
}

# UI exact paths (/, /favicon.ico, /ui) — priority 10.
resource "aws_lb_listener_rule" "ui_exact" {
  listener_arn = local.rules_listener_arn
  priority     = 10

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.ui.arn
  }

  condition {
    path_pattern {
      values = local.ui_exact_paths
    }
  }

  tags = local.tags
}

# UI prefix paths (/_next/*, /litellm-asset-prefix/*, /assets/*, /ui/*) — priority 20.
resource "aws_lb_listener_rule" "ui_prefix" {
  listener_arn = local.rules_listener_arn
  priority     = 20

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.ui.arn
  }

  condition {
    path_pattern {
      values = local.ui_path_prefixes
    }
  }

  tags = local.tags
}

# Gateway prefix rules — one per chunk-of-5 because ALB caps a path-pattern
# condition at 5 values. Priorities 100..(100 + N).
resource "aws_lb_listener_rule" "gateway" {
  for_each = { for idx, chunk in local.gateway_path_chunks : idx => chunk }

  listener_arn = local.rules_listener_arn
  priority     = 100 + tonumber(each.key)

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.gateway.arn
  }

  condition {
    path_pattern {
      values = each.value
    }
  }

  tags = local.tags
}
