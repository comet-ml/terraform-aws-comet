locals {
  volume_type                  = "gp3"
  volume_encrypted             = false
  volume_delete_on_termination = true

  # Check if additional S3 bucket ARNs are provided
  has_additional_s3_buckets = var.additional_s3_bucket_arns != null && length(var.additional_s3_bucket_arns) > 0

  # Build the IAM policies map for node groups
  # Combines the comet S3 policy (if enabled) with additional S3 policy (if buckets provided)
  node_group_iam_policies = merge(
    var.s3_enabled ? { comet_s3_access = var.comet_ec2_s3_iam_policy } : {},
    local.has_additional_s3_buckets ? { additional_s3_access = aws_iam_policy.additional_s3_bucket_policy[0].arn } : {}
  )

  # Auto-generate security group rules for private access CIDRs
  private_access_sg_rules = var.eks_cluster_endpoint_private_access && length(var.eks_private_access_cidrs) > 0 ? {
    for idx, cidr in var.eks_private_access_cidrs : "private_access_${idx}" => {
      description = "Allow private access from ${cidr}"
      protocol    = "-1" # All protocols
      from_port   = 0
      to_port     = 0
      type        = "ingress"
      cidr_blocks = [cidr]
    }
  } : {}

  # Merge auto-generated rules with any additional custom rules
  cluster_security_group_rules = merge(
    local.private_access_sg_rules,
    var.eks_cluster_security_group_additional_rules
  )

  # Node SG rules opened for cluster-managed addons that expose metrics
  # APIs the kube-apiserver must reach. metrics-server listens on 10251 by
  # default on EKS builds; the upstream EKS module only opens the standard
  # webhook ports (443/4443/6443/8443/9443) and kubelet (10250).
  node_security_group_additional_rules = var.eks_enable_metrics_server ? {
    metrics_server_10251 = {
      description                   = "Cluster API to node metrics-server 10251/tcp"
      protocol                      = "tcp"
      from_port                     = 10251
      to_port                       = 10251
      type                          = "ingress"
      source_cluster_security_group = true
    }
  } : {}

  # Tags the Cluster Autoscaler uses for auto-discovery of ASGs. Applied
  # via `eks_managed_node_group_defaults.tags` so every managed nodegroup
  # inherits them automatically. When CA is disabled this is empty and the
  # tags are not applied.
  cluster_autoscaler_asg_tags = var.eks_enable_cluster_autoscaler ? {
    "k8s.io/cluster-autoscaler/enabled"                 = "true"
    "k8s.io/cluster-autoscaler/${var.eks_cluster_name}" = "owned"
  } : {}

  # Build access entries for admin roles
  admin_access_entries = {
    for arn in var.eks_admin_role_arns : arn => {
      principal_arn = arn
      type          = "STANDARD"
      policy_associations = {
        admin = {
          policy_arn = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
          access_scope = {
            type = "cluster"
          }
        }
      }
    }
  }
}

data "aws_iam_policy" "ebs_csi_policy" {
  arn = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}

# IAM policy for additional S3 bucket access (only created if additional_s3_bucket_arns is provided)
resource "aws_iam_policy" "additional_s3_bucket_policy" {
  count = local.has_additional_s3_buckets ? 1 : 0

  name        = "additional-s3-access-policy-${var.eks_cluster_name}"
  description = "Policy for access to additional S3 buckets from EKS cluster ${var.eks_cluster_name}"

  policy = jsonencode({
    Version = "2012-10-17",
    Statement = [
      {
        Effect = "Allow",
        Action = [
          "s3:GetObject",
          "s3:PutObject",
          "s3:DeleteObject",
          "s3:ListBucket",
          "s3:ListBucket*",
          "s3:PutBucket*",
          "s3:GetBucket*",
          "s3:AbortMultipartUpload",
          "s3:ListMultipartUploadParts",
          "s3:ListBucketMultipartUploads"
        ],
        Resource = flatten([
          for arn in var.additional_s3_bucket_arns : [
            arn,
            "${arn}/*"
          ]
        ])
      }
    ]
  })
}

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 20.31.6"

  cluster_name                    = var.eks_cluster_name
  cluster_version                 = var.eks_cluster_version
  cluster_endpoint_public_access  = var.eks_cluster_endpoint_public_access
  cluster_endpoint_private_access = var.eks_cluster_endpoint_private_access

  cluster_security_group_additional_rules = local.cluster_security_group_rules
  node_security_group_additional_rules    = local.node_security_group_additional_rules

  authentication_mode                      = var.eks_authentication_mode
  enable_cluster_creator_admin_permissions = var.eks_enable_cluster_creator_admin_permissions

  access_entries = local.admin_access_entries

  vpc_id     = var.vpc_id
  subnet_ids = var.eks_private_subnets

  eks_managed_node_group_defaults = {
    ami_type                   = var.eks_mng_ami_type
    enable_bootstrap_user_data = true
    platform                   = startswith(var.eks_mng_ami_type, "AL2023") ? "al2023" : "linux"
    # common_tags on the nodegroup propagate to instances; CA discovery
    # tags must be on the ASG so the autoscaler can match them.
    tags = merge(var.common_tags, local.cluster_autoscaler_asg_tags)
  }

  eks_managed_node_groups = merge(
    # Admin Node Group
    var.enable_admin_node_group ? {
      admin = merge({
        name           = var.eks_admin_name
        instance_types = var.eks_admin_instance_types
        min_size       = var.eks_admin_min_size
        max_size       = var.eks_admin_max_size
        desired_size   = var.eks_admin_desired_size
        block_device_mappings = {
          xvda = {
            device_name = "/dev/xvda"
            ebs = {
              volume_size           = var.eks_mng_disk_size
              volume_type           = local.volume_type
              encrypted             = local.volume_encrypted
              delete_on_termination = local.volume_delete_on_termination
            }
          }
        }
        labels = {
          nodegroup_name = "admin"
        }
        tags                         = var.common_tags
        tags_propagate_at_launch     = true
        launch_template_version      = "$Latest"
        iam_role_additional_policies = local.node_group_iam_policies
        },
        var.eks_admin_ami_type != null ? { ami_type = var.eks_admin_ami_type } : {},
      var.eks_admin_subnet_ids != null ? { subnet_ids = var.eks_admin_subnet_ids } : {})
    } : {},
    # Comet Node Group
    var.enable_comet_node_group ? {
      comet = merge({
        name           = var.eks_comet_name
        instance_types = var.eks_comet_instance_types
        min_size       = var.eks_comet_min_size
        max_size       = var.eks_comet_max_size
        desired_size   = var.eks_comet_desired_size
        block_device_mappings = {
          xvda = {
            device_name = "/dev/xvda"
            ebs = {
              volume_size           = var.eks_mng_disk_size
              volume_type           = local.volume_type
              encrypted             = local.volume_encrypted
              delete_on_termination = local.volume_delete_on_termination
            }
          }
        }
        labels = {
          nodegroup_name = "comet"
        }
        tags                         = var.common_tags
        tags_propagate_at_launch     = true
        launch_template_version      = "$Latest"
        iam_role_additional_policies = local.node_group_iam_policies
        },
        var.eks_comet_ami_type != null ? { ami_type = var.eks_comet_ami_type } : {},
      var.eks_comet_subnet_ids != null ? { subnet_ids = var.eks_comet_subnet_ids } : {})
    } : {},
    # Druid Node Group
    (var.enable_druid_node_group && var.enable_mpm_infra) ? {
      druid = {
        name           = var.eks_druid_name
        instance_types = var.eks_druid_instance_types
        min_size       = var.eks_druid_min_size
        max_size       = var.eks_druid_max_size
        desired_size   = var.eks_druid_desired_size
        block_device_mappings = {
          xvda = {
            device_name = "/dev/xvda"
            ebs = {
              volume_size           = var.eks_mng_disk_size
              volume_type           = local.volume_type
              encrypted             = local.volume_encrypted
              delete_on_termination = local.volume_delete_on_termination
            }
          }
        }
        labels = {
          nodegroup_name = "druid"
        }
        tags                         = var.common_tags
        tags_propagate_at_launch     = true
        launch_template_version      = "$Latest"
        iam_role_additional_policies = local.node_group_iam_policies
      }
    } : {},
    # Airflow Node Group
    (var.enable_airflow_node_group && var.enable_mpm_infra) ? {
      airflow = {
        name           = var.eks_airflow_name
        instance_types = var.eks_airflow_instance_types
        min_size       = var.eks_airflow_min_size
        max_size       = var.eks_airflow_max_size
        desired_size   = var.eks_airflow_desired_size
        block_device_mappings = {
          xvda = {
            device_name = "/dev/xvda"
            ebs = {
              volume_size           = var.eks_mng_disk_size
              volume_type           = local.volume_type
              encrypted             = local.volume_encrypted
              delete_on_termination = local.volume_delete_on_termination
            }
          }
        }
        labels = {
          nodegroup_name = "airflow"
        }
        tags                         = var.common_tags
        tags_propagate_at_launch     = true
        launch_template_version      = "$Latest"
        iam_role_additional_policies = local.node_group_iam_policies
      }
    } : {},
    # ClickHouse Node Group
    var.enable_clickhouse_node_group ? {
      clickhouse = merge({
        name           = var.eks_clickhouse_name
        instance_types = var.eks_clickhouse_instance_types
        min_size       = var.eks_clickhouse_min_size
        max_size       = var.eks_clickhouse_max_size
        desired_size   = var.eks_clickhouse_desired_size
        block_device_mappings = {
          xvda = {
            device_name = "/dev/xvda"
            ebs = {
              volume_size           = var.eks_clickhouse_volume_size
              volume_type           = var.eks_clickhouse_volume_type
              encrypted             = var.eks_clickhouse_volume_encrypted
              delete_on_termination = var.eks_clickhouse_delete_on_termination
            }
          }
        }
        labels = {
          nodegroup_name = "clickhouse"
        }
        taints                       = var.eks_clickhouse_taints
        tags                         = var.common_tags
        tags_propagate_at_launch     = true
        launch_template_version      = "$Latest"
        iam_role_additional_policies = local.node_group_iam_policies
        },
        var.eks_clickhouse_ami_type != null ? { ami_type = var.eks_clickhouse_ami_type } : {},
      var.eks_clickhouse_subnet_ids != null ? { subnet_ids = var.eks_clickhouse_subnet_ids } : {})
    } : {},
    # Additional custom node groups
    var.additional_node_groups
  )
}


module "irsa-ebs-csi" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-assumable-role-with-oidc"
  version = "4.7.0"

  create_role                   = true
  role_name                     = "AmazonEKSTFEBSCSIRole-${module.eks.cluster_name}"
  provider_url                  = module.eks.oidc_provider
  role_policy_arns              = [data.aws_iam_policy.ebs_csi_policy.arn]
  oidc_fully_qualified_subjects = ["system:serviceaccount:kube-system:ebs-csi-controller-sa"]
}

locals {
  # Unpinned, eks-blueprints-addons resolves the most recent addon version, so any apply can upgrade it.
  core_addon_pins = { for name, version in var.eks_core_addon_versions : name => { addon_version = version } }
}

module "eks_blueprints_addons" {
  source  = "aws-ia/eks-blueprints-addons/aws"
  version = "1.9.1"

  cluster_name      = module.eks.cluster_name
  cluster_endpoint  = module.eks.cluster_endpoint
  oidc_provider_arn = module.eks.oidc_provider_arn
  cluster_version   = module.eks.cluster_version

  eks_addons = merge(
    {
      coredns = lookup(local.core_addon_pins, "coredns", {})
      # NetworkPolicy objects are ignored until enableNetworkPolicy runs the aws-eks-nodeagent.
      vpc-cni = merge(
        lookup(local.core_addon_pins, "vpc-cni", {}),
        var.eks_enable_network_policy ? {
          configuration_values = jsonencode({ enableNetworkPolicy = "true" })
        } : {}
      )
      kube-proxy = lookup(local.core_addon_pins, "kube-proxy", {})
      aws-ebs-csi-driver = merge(
        lookup(local.core_addon_pins, "aws-ebs-csi-driver", {}),
        { service_account_role_arn = module.irsa-ebs-csi.iam_role_arn }
      )
    },
    # metrics-server is required for HPA and `kubectl top`. It runs in
    # kube-system and listens on port 10251; node SG rule above lets the
    # kube-apiserver reach it.
    var.eks_enable_metrics_server ? {
      metrics-server = merge(
        {},
        var.eks_metrics_server_addon_version != null ? {
          addon_version = var.eks_metrics_server_addon_version
        } : {}
      )
    } : {}
  )

  enable_aws_load_balancer_controller = var.eks_aws_load_balancer_controller
  enable_cert_manager                 = var.eks_cert_manager
  enable_aws_cloudwatch_metrics       = var.eks_aws_cloudwatch_metrics
  enable_external_dns                 = var.eks_external_dns
  external_dns_route53_zone_arns      = var.eks_external_dns_r53_zones
}

#########################################
#### Cluster Autoscaler IRSA Role ####
#########################################
# Allows the cluster-autoscaler service account (deployed out-of-band by
# ArgoCD) to describe and modify EKS-managed ASGs. ASG auto-discovery is
# driven by the `k8s.io/cluster-autoscaler/*` tags applied via
# `eks_managed_node_group_defaults.tags` above.
module "cluster_autoscaler_irsa_role" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
  version = "~> 5.39"

  count = var.eks_enable_cluster_autoscaler ? 1 : 0

  role_name                        = "${var.environment}-cluster-autoscaler"
  attach_cluster_autoscaler_policy = true
  cluster_autoscaler_cluster_names = [var.eks_cluster_name]

  oidc_providers = {
    ex = {
      provider_arn               = module.eks.oidc_provider_arn
      namespace_service_accounts = ["kube-system:cluster-autoscaler"]
    }
  }

  tags = merge(
    var.common_tags,
    {
      Name        = "${var.environment}-cluster-autoscaler"
      Description = "IRSA role for Cluster Autoscaler to manage EKS-managed ASGs"
    }
  )
}

resource "kubernetes_storage_class" "gp3" {
  metadata {
    name = "gp3"
    annotations = {
      "storageclass.kubernetes.io/is-default-class" = "true"
    }
  }

  storage_provisioner = "ebs.csi.aws.com"

  parameters = {
    type = "gp3"
    # Optionally, set iops and throughput:
    # iops       = "3000"
    # throughput = "125"
  }

  reclaim_policy         = "Delete"
  volume_binding_mode    = "WaitForFirstConsumer"
  allow_volume_expansion = true
}