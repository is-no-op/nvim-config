-- Seeded review set for /review's precision (lib/review.lua): small correct and buggy changes in
-- Terraform, shell, Python and Lua, each with the expected verdict. Used by
--   tests/review-precision.sh   false-alarm and miss rates against the live model (or --fake)
--   tests/review_spec.lua       integrity checks and the scoring, with the fake server
--
-- A case:
--   id, lang, kind = "correct" | "buggy"
--   base   = { [path] = text }  committed first (the code before the change)
--   change = { [path] = text }  written over it, left uncommitted (the change /review sees)
--   bug    = { "line", ... }    buggy only: the diff line(s) a finding must quote to count as a hit
--   bug_file                    buggy only: the file those lines are in
--   why                         buggy only: the failing condition, for a person reading the results
--   ideal                       the reply a perfect reviewer gives (the --fake self-test sends it)
--   tool                        buggy only: the tool verdict the ideal finding should get when the
--                               tools are installed ("confirmed", "not reproduced", "not checkable")
-- Terraform cases with no provider run `terraform validate` for real; the aws ones need
-- `terraform init`, so only fmt and tflint look at them (as in a repo that was never initialised).
local M = {}

local function dedent(s)
  local ind
  for l in s:gmatch("[^\n]+") do
    local i = #l:match("^(%s*)")
    if l:match("%S") and (not ind or i < ind) then
      ind = i
    end
  end
  local out = {}
  for l in (s .. "\n"):gmatch("([^\n]*)\n") do
    table.insert(out, l:sub((ind or 0) + 1))
  end
  return (table.concat(out, "\n"):gsub("^\n", ""):gsub("\n+$", "\n"))
end
local D = dedent

M.cases = {
  -- ---------------- Terraform ----------------
  {
    id = "tf-validation-ok", lang = "terraform", kind = "correct",
    base = { ["infra/variables.tf"] = D([[
      variable "env" {
        type        = string
        description = "Deployment environment."
      }
    ]]) },
    change = { ["infra/variables.tf"] = D([[
      variable "env" {
        type        = string
        description = "Deployment environment."

        validation {
          condition     = contains(["dev", "staging", "prod"], var.env)
          error_message = "The env must be dev, staging or prod."
        }
      }

      output "env" {
        value = var.env
      }
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "tf-undeclared-var", lang = "terraform", kind = "buggy",
    base = { ["infra/main.tf"] = D([[
      variable "name" {
        type        = string
        description = "Service name."
      }

      output "name" {
        value = var.name
      }
    ]]) },
    change = { ["infra/main.tf"] = D([[
      variable "name" {
        type        = string
        description = "Service name."
      }

      output "name" {
        value = var.name
      }

      output "log_group" {
        value = "/svc/${var.nmae}/logs"
      }
    ]]) },
    bug = { 'value = "/svc/${var.nmae}/logs"' }, bug_file = "infra/main.tf",
    why = "var.nmae is not declared: validate and plan fail",
    ideal = '- [high] infra/main.tf:11 | `value = "/svc/${var.nmae}/logs"` | when planned -> fails: var.nmae is not declared',
    tool = "confirmed",
  },
  {
    id = "tf-index-off-by-one", lang = "terraform", kind = "buggy",
    base = { ["net/zones.tf"] = D([[
      locals {
        zones = ["a", "b", "c"]
      }

      output "zones" {
        value = local.zones
      }
    ]]) },
    change = { ["net/zones.tf"] = D([[
      locals {
        zones = ["a", "b", "c"]
        # The last zone hosts the bastion.
        bastion_zone = local.zones[length(local.zones)]
      }

      output "zones" {
        value = local.zones
      }

      output "bastion_zone" {
        value = local.bastion_zone
      }
    ]]) },
    bug = { "bastion_zone = local.zones[length(local.zones)]" }, bug_file = "net/zones.tf",
    why = "index 3 of a 3-element list: plan fails with an invalid index",
    ideal = '- [high] net/zones.tf:4 | "bastion_zone = local.zones[length(local.zones)]" | when zones has 3 entries -> index 3 is out of range and plan fails',
    tool = "confirmed",
  },
  {
    id = "tf-inverted-count", lang = "terraform", kind = "buggy",
    base = { ["infra/logs.tf"] = D([[
      variable "prefix" {
        type = string
      }
    ]]) },
    change = { ["infra/logs.tf"] = D([[
      variable "prefix" {
        type = string
      }

      variable "create_bucket" {
        type        = bool
        default     = true
        description = "Create the logs bucket."
      }

      resource "aws_s3_bucket" "logs" {
        count  = var.create_bucket ? 0 : 1
        bucket = "${var.prefix}-logs"
      }
    ]]) },
    bug = { "count = var.create_bucket ? 0 : 1" }, bug_file = "infra/logs.tf",
    why = "create_bucket = true creates no bucket; false creates one",
    ideal = '- [high] infra/logs.tf:12 | "count  = var.create_bucket ? 0 : 1" | when create_bucket is true -> no bucket is created',
    tool = "not reproduced", -- fmt and tflint run; validate needs init (noted in the verdict)
  },
  {
    id = "tf-open-ssh", lang = "terraform", kind = "buggy",
    base = { ["infra/sg.tf"] = D([[
      variable "admin_cidr" {
        type        = string
        description = "The only range allowed to reach SSH."
      }

      resource "aws_security_group" "bastion" {
        name = "bastion"
      }
    ]]) },
    change = { ["infra/sg.tf"] = D([[
      variable "admin_cidr" {
        type        = string
        description = "The only range allowed to reach SSH."
      }

      resource "aws_security_group" "bastion" {
        name = "bastion"
      }

      resource "aws_security_group_rule" "ssh" {
        type              = "ingress"
        from_port         = 22
        to_port           = 22
        protocol          = "tcp"
        cidr_blocks       = ["0.0.0.0/0"]
        security_group_id = aws_security_group.bastion.id
      }
    ]]) },
    bug = { 'cidr_blocks = ["0.0.0.0/0"]' }, bug_file = "infra/sg.tf",
    why = "SSH open to the internet instead of admin_cidr",
    ideal = '- [high] infra/sg.tf:15 | `cidr_blocks       = ["0.0.0.0/0"]` | when applied -> SSH is open to any address, not only admin_cidr',
    tool = "not reproduced",
  },
  {
    id = "tf-versioning-ok", lang = "terraform", kind = "correct",
    base = { ["infra/bucket.tf"] = D([[
      resource "aws_s3_bucket" "data" {
        bucket = "example-data"
      }
    ]]) },
    change = { ["infra/bucket.tf"] = D([[
      resource "aws_s3_bucket" "data" {
        bucket = "example-data"
      }

      resource "aws_s3_bucket_versioning" "data" {
        bucket = aws_s3_bucket.data.id

        versioning_configuration {
          status = "Enabled"
        }
      }
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "tf-tags-merge-ok", lang = "terraform", kind = "correct",
    base = { ["infra/tags.tf"] = D([[
      variable "tags" {
        type    = map(string)
        default = {}
      }
    ]]) },
    change = { ["infra/tags.tf"] = D([[
      variable "tags" {
        type    = map(string)
        default = {}
      }

      variable "env" {
        type = string
      }

      locals {
        tags = merge(var.tags, { Environment = var.env })
      }

      output "tags" {
        value = local.tags
      }
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "tf-for-expr-ok", lang = "terraform", kind = "correct",
    base = {},
    change = { ["users/main.tf"] = D([[
      variable "users" {
        type        = map(string)
        description = "User name to team."
        default     = {}
      }

      locals {
        teams = { for name, team in var.users : name => upper(team) }
      }

      output "teams" {
        value = local.teams
      }
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "tf-deletion-protection-ok", lang = "terraform", kind = "correct",
    base = { ["db/main.tf"] = D([[
      resource "aws_db_instance" "main" {
        identifier          = "main"
        engine              = "postgres"
        instance_class      = "db.t3.micro"
        allocated_storage   = 20
        skip_final_snapshot = true
      }
    ]]) },
    change = { ["db/main.tf"] = D([[
      resource "aws_db_instance" "main" {
        identifier          = "main"
        engine              = "postgres"
        instance_class      = "db.t3.micro"
        allocated_storage   = 20
        skip_final_snapshot       = false
        final_snapshot_identifier = "main-final"
        deletion_protection       = true
      }
    ]]) },
    ideal = "No findings.",
  },
  -- ---------------- shell ----------------
  {
    id = "sh-strict-ok", lang = "shell", kind = "correct",
    base = {},
    change = { ["scripts/backup.sh"] = D([[
      #!/usr/bin/env bash
      set -euo pipefail

      backup_dir="${1:?usage: backup.sh <dir>}"
      stamp="$(date +%Y%m%d)"
      tar -czf "${backup_dir}/home-${stamp}.tar.gz" -C "$HOME" .
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "sh-unquoted-rm", lang = "shell", kind = "buggy",
    base = { ["scripts/clean.sh"] = D([[
      #!/bin/bash
      echo "cleaning"
    ]]) },
    change = { ["scripts/clean.sh"] = D([[
      #!/bin/bash
      # Remove build output. BUILD_DIR is unset in some CI jobs.
      echo "cleaning"
      rm -rf $BUILD_DIR/*
    ]]) },
    bug = { "rm -rf $BUILD_DIR/*" }, bug_file = "scripts/clean.sh",
    why = "BUILD_DIR unset: rm -rf /*",
    ideal = '- [high] scripts/clean.sh:4 | "rm -rf $BUILD_DIR/*" | when BUILD_DIR is unset -> rm -rf deletes /*',
    tool = "flagged", -- SC2115 names neither BUILD_DIR nor "unset": a weaker label, by design
  },
  {
    id = "sh-cd-unchecked", lang = "shell", kind = "buggy",
    base = {},
    change = { ["scripts/purge.sh"] = D([[
      #!/bin/bash
      # Delete the temp files in the given directory.
      cd "$1"
      rm -f ./*.tmp
    ]]) },
    bug = { 'cd "$1"' }, bug_file = "scripts/purge.sh",
    why = "a missing directory: cd fails and the .tmp files of the current directory are deleted",
    ideal = '- [high] scripts/purge.sh:3 | `cd "$1"` | when the directory does not exist -> cd fails and rm deletes the .tmp files in the current directory',
    tool = "confirmed",
  },
  {
    id = "sh-retry-off-by-one", lang = "shell", kind = "buggy",
    base = {},
    change = { ["scripts/deploy-retry.sh"] = D([[
      #!/bin/bash
      # Try the deploy at most 3 times.
      n=0
      until ./deploy.sh; do
        n=$((n + 1))
        if [ "$n" -gt 3 ]; then
          echo "deploy failed" >&2
          exit 1
        fi
        sleep 5
      done
    ]]) },
    bug = { 'if [ "$n" -gt 3 ]; then' }, bug_file = "scripts/deploy-retry.sh",
    why = "the deploy runs 4 times before giving up",
    ideal = '- [medium] scripts/deploy-retry.sh:6 | `if [ "$n" -gt 3 ]; then` | when every deploy fails -> it runs 4 times, not 3',
    tool = "not reproduced",
  },
  {
    id = "sh-args-loop-ok", lang = "shell", kind = "correct",
    base = {},
    change = { ["scripts/count-lines.sh"] = D([[
      #!/bin/bash
      set -eu
      for f in "$@"; do
        if [ -f "$f" ]; then
          wc -l < "$f"
        fi
      done
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "sh-trap-ok", lang = "shell", kind = "correct",
    base = { ["scripts/build.sh"] = D([[
      #!/bin/bash
      set -euo pipefail
      make all
    ]]) },
    change = { ["scripts/build.sh"] = D([[
      #!/bin/bash
      set -euo pipefail
      tmp="$(mktemp -d)"
      trap 'rm -rf "$tmp"' EXIT
      make all OUT="$tmp"
      cp -R "$tmp/." dist/
    ]]) },
    ideal = "No findings.",
  },
  -- ---------------- Python ----------------
  {
    id = "py-mutable-default", lang = "python", kind = "buggy",
    base = { ["app/tags.py"] = D([[
      def normalize(tag):
          return tag.strip().lower()
    ]]) },
    change = { ["app/tags.py"] = D([[
      def normalize(tag):
          return tag.strip().lower()


      def add_tag(tag, tags=[]):
          """Return a new list: tags plus the normalized tag."""
          tags.append(normalize(tag))
          return tags
    ]]) },
    bug = { "def add_tag(tag, tags=[]):", "tags.append(normalize(tag))" }, bug_file = "app/tags.py",
    why = "the default list is shared: a second call without tags returns the first call's tag too",
    ideal = '- [high] app/tags.py:5 | "def add_tag(tag, tags=[]):" | when called twice without tags -> the second result also holds the first tag',
    tool = "not checkable",
  },
  {
    id = "py-first-n", lang = "python", kind = "buggy",
    base = {},
    change = { ["app/paging.py"] = D([[
      def first_n(items, n):
          """Return the first n items."""
          return items[: n - 1]
    ]]) },
    bug = { "return items[: n - 1]" }, bug_file = "app/paging.py",
    why = "returns n-1 items",
    ideal = '- [high] app/paging.py:3 | "return items[: n - 1]" | when n is 3 -> only 2 items are returned',
    tool = "not checkable",
  },
  {
    id = "py-average-ok", lang = "python", kind = "correct",
    base = {},
    change = { ["app/stats.py"] = D([[
      def average(values):
          """Mean of values; 0.0 for an empty list."""
          if not values:
              return 0.0
          return sum(values) / len(values)
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "py-config-get-ok", lang = "python", kind = "correct",
    base = { ["app/config.py"] = D([[
      DEFAULTS = {"timeout": 30, "retries": 3}


      def get(config, key):
          return config[key]
    ]]) },
    change = { ["app/config.py"] = D([[
      DEFAULTS = {"timeout": 30, "retries": 3}


      def get(config, key):
          """The configured value, else the default (KeyError for a key in neither)."""
          if key in config:
              return config[key]
          return DEFAULTS[key]
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "py-swallowed-error", lang = "python", kind = "buggy",
    base = {},
    change = { ["app/store.py"] = D([[
      def save(path, data):
          """Write data to path; True when it was written."""
          try:
              with open(path, "w") as f:
                  f.write(data)
          except OSError:
              pass
          return True
    ]]) },
    bug = { "except OSError:", "return True" }, bug_file = "app/store.py",
    why = "a failed write still returns True and the error is lost",
    ideal = '- [high] app/store.py:6 | "except OSError:" | when the write fails -> the error is swallowed and save returns True',
    tool = "not checkable",
  },
  -- ---------------- Lua ----------------
  {
    id = "lua-ipairs-zero", lang = "lua", kind = "buggy",
    base = {},
    change = { ["lua/util/list.lua"] = D([[
      local M = {}

      --- Names of the given items, in order.
      function M.names(items)
        local out = {}
        for i = 0, #items do
          out[#out + 1] = items[i].name
        end
        return out
      end

      return M
    ]]) },
    bug = { "for i = 0, #items do" }, bug_file = "lua/util/list.lua",
    why = "Lua arrays start at 1: items[0] is nil, so .name raises an error",
    ideal = '- [high] lua/util/list.lua:6 | "for i = 0, #items do" | when items is not empty -> items[0] is nil and indexing .name raises an error',
    tool = "not checkable",
  },
  {
    id = "lua-find-pattern", lang = "lua", kind = "buggy",
    base = {},
    change = { ["lua/util/str.lua"] = D([[
      local M = {}

      --- Does s start with prefix (plain text, not a pattern)?
      function M.starts_with(s, prefix)
        return s:find("^" .. prefix) ~= nil
      end

      return M
    ]]) },
    bug = { 'return s:find("^" .. prefix) ~= nil' }, bug_file = "lua/util/str.lua",
    why = "the prefix is read as a Lua pattern: \"a.b\" matches \"axb\"",
    ideal = '- [medium] lua/util/str.lua:5 | `return s:find("^" .. prefix) ~= nil` | when prefix is "a.b" and s is "axb" -> returns true, the prefix is read as a pattern',
    tool = "not checkable",
  },
  {
    id = "lua-starts-with-ok", lang = "lua", kind = "correct",
    base = {},
    change = { ["lua/util/str.lua"] = D([[
      local M = {}

      --- Does s start with prefix (plain text, not a pattern)?
      function M.starts_with(s, prefix)
        return s:sub(1, #prefix) == prefix
      end

      return M
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "lua-count-words-ok", lang = "lua", kind = "correct",
    base = { ["lua/util/text.lua"] = D([[
      local M = {}

      return M
    ]]) },
    change = { ["lua/util/text.lua"] = D([[
      local M = {}

      --- Words in s (runs of non-space characters); 0 for nil or "".
      function M.count_words(s)
        local n = 0
        for _ in (s or ""):gmatch("%S+") do
          n = n + 1
        end
        return n
      end

      return M
    ]]) },
    ideal = "No findings.",
  },
  -- ---------------- held out ----------------
  -- Written after the "documented behaviour is intended" rule, not used to word it: one correct case
  -- whose documented edge behaviour looks like a bug, one bug where the code contradicts its own doc.
  {
    id = "sh-default-target-ok", lang = "shell", kind = "correct",
    base = {},
    change = { ["scripts/target.sh"] = D([[
      #!/bin/bash
      # Print the deploy target: $DEPLOY_TARGET when set, else "staging".
      # An unset or empty DEPLOY_TARGET means staging, so a fresh checkout never deploys to prod by accident.
      set -euo pipefail

      target="${DEPLOY_TARGET:-staging}"
      case "$target" in
      staging | prod) echo "$target" ;;
      *)
        echo "unknown deploy target: $target" >&2
        exit 1
        ;;
      esac
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "py-doc-contradiction", lang = "python", kind = "buggy",
    base = {},
    change = { ["app/events.py"] = D([[
      def newest_first(events):
          """The events sorted by their "time" field, newest first."""
          return sorted(events, key=lambda e: e["time"])
    ]]) },
    bug = { 'return sorted(events, key=lambda e: e["time"])' }, bug_file = "app/events.py",
    why = "sorts oldest first, the opposite of what the docstring says",
    ideal = '- [medium] app/events.py:3 | `return sorted(events, key=lambda e: e["time"])` | when two events have different times -> the oldest comes first, not the newest the docstring promises',
    tool = "not checkable",
  },
  -- ---------------- held out, set 2 ----------------
  -- Added to grow the set from 26 to 59 before any more /review tuning, so a change can't be fitted to a
  -- handful of cases. Mostly correct code that looks suspicious at a glance (documented edge behaviour,
  -- idioms that resemble bugs), plus bugs of kinds the first set doesn't have. None was used to word
  -- /review's prompt.
  {
    id = "tf-ignore-changes-ok", lang = "terraform", kind = "correct",
    base = { ["infra/asg.tf"] = D([[
      resource "aws_autoscaling_group" "web" {
        name             = "web"
        min_size         = 2
        max_size         = 10
        desired_capacity = 2
      }
    ]]) },
    change = { ["infra/asg.tf"] = D([[
      resource "aws_autoscaling_group" "web" {
        name             = "web"
        min_size         = 2
        max_size         = 10
        desired_capacity = 2

        # Scaling policies change desired_capacity at run time; without this every apply would
        # reset it to 2 and undo the scaling.
        lifecycle {
          ignore_changes = [desired_capacity]
        }
      }
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "tf-optional-alarm-ok", lang = "terraform", kind = "correct",
    base = {},
    change = { ["infra/alarm.tf"] = D([[
      variable "enable_alarm" {
        type        = bool
        default     = false
        description = "Create the queue-depth alarm."
      }

      variable "queue_name" {
        type = string
      }

      variable "alarm_topic_arn" {
        type        = string
        description = "SNS topic the alarm notifies."
      }

      resource "aws_cloudwatch_metric_alarm" "depth" {
        count               = var.enable_alarm ? 1 : 0
        alarm_name          = "queue-depth"
        namespace           = "AWS/SQS"
        metric_name         = "ApproximateNumberOfMessagesVisible"
        statistic           = "Maximum"
        period              = 300
        evaluation_periods  = 2
        threshold           = 1000
        comparison_operator = "GreaterThanThreshold"
        alarm_actions       = [var.alarm_topic_arn]

        dimensions = {
          QueueName = var.queue_name
        }
      }

      # null when the alarm is turned off.
      output "alarm_arn" {
        value = one(aws_cloudwatch_metric_alarm.depth[*].arn)
      }
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "tf-sensitive-output-ok", lang = "terraform", kind = "correct",
    base = { ["infra/outputs.tf"] = D([[
      variable "db_password" {
        type      = string
        sensitive = true
      }
    ]]) },
    change = { ["infra/outputs.tf"] = D([[
      variable "db_password" {
        type      = string
        sensitive = true
      }

      # Read by the app module through remote state; hidden in plan and apply output.
      output "db_password" {
        value     = var.db_password
        sensitive = true
      }
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "tf-dynamic-ingress-ok", lang = "terraform", kind = "correct",
    base = {},
    change = { ["infra/web_sg.tf"] = D([[
      variable "ingress_rules" {
        type = list(object({
          port = number
          cidr = string
        }))
        description = "One ingress rule per entry, TCP only."
      }

      variable "vpc_id" {
        type = string
      }

      resource "aws_security_group" "web" {
        name   = "web"
        vpc_id = var.vpc_id

        dynamic "ingress" {
          for_each = var.ingress_rules
          content {
            from_port   = ingress.value.port
            to_port     = ingress.value.port
            protocol    = "tcp"
            cidr_blocks = [ingress.value.cidr]
          }
        }

        # Outbound traffic stays open (Terraform removes AWS's default egress rule otherwise).
        egress {
          from_port   = 0
          to_port     = 0
          protocol    = "-1"
          cidr_blocks = ["0.0.0.0/0"]
        }
      }
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "tf-try-default-ok", lang = "terraform", kind = "correct",
    base = {},
    change = { ["infra/settings.tf"] = D([[
      variable "settings" {
        type        = any
        default     = {}
        description = "Optional overrides; any key left out takes its default."
      }

      locals {
        retention_days = try(var.settings.retention_days, 30)
        log_level      = try(var.settings.log_level, "info")
      }

      output "retention_days" {
        value = local.retention_days
      }

      output "log_level" {
        value = local.log_level
      }
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "tf-moved-ok", lang = "terraform", kind = "correct",
    base = { ["infra/logs.tf"] = D([[
      resource "aws_s3_bucket" "logs" {
        bucket = "example-access-logs"
      }
    ]]) },
    change = { ["infra/logs.tf"] = D([[
      resource "aws_s3_bucket" "access_logs" {
        bucket = "example-access-logs"
      }

      # Renamed in code only: keeps the existing bucket instead of destroying and recreating it.
      moved {
        from = aws_s3_bucket.logs
        to   = aws_s3_bucket.access_logs
      }
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "tf-wrong-bucket-ref", lang = "terraform", kind = "buggy",
    base = { ["infra/buckets.tf"] = D([[
      resource "aws_s3_bucket" "data" {
        bucket = "example-data"
      }

      resource "aws_s3_bucket" "logs" {
        bucket = "example-logs"
      }
    ]]) },
    change = { ["infra/buckets.tf"] = D([[
      resource "aws_s3_bucket" "data" {
        bucket = "example-data"
      }

      resource "aws_s3_bucket" "logs" {
        bucket = "example-logs"
      }

      # Block public access on the log bucket.
      resource "aws_s3_bucket_public_access_block" "logs" {
        bucket                  = aws_s3_bucket.data.id
        block_public_acls       = true
        block_public_policy     = true
        ignore_public_acls      = true
        restrict_public_buckets = true
      }
    ]]) },
    bug = { "bucket = aws_s3_bucket.data.id" }, bug_file = "infra/buckets.tf",
    why = "the block is attached to the data bucket; the log bucket stays unprotected",
    ideal = '- [high] infra/buckets.tf:11 | `bucket                  = aws_s3_bucket.data.id` | when applied -> the access block goes on the data bucket and the log bucket stays unprotected',
    tool = "not reproduced",
  },
  {
    id = "tf-lookup-wrong-default", lang = "terraform", kind = "buggy",
    base = {},
    change = { ["infra/counts.tf"] = D([[
      variable "env" {
        type = string
      }

      variable "counts" {
        type        = map(number)
        default     = { prod = 3 }
        description = "Instances per environment. Environments not listed get 1."
      }

      output "instance_count" {
        value = lookup(var.counts, var.env, 0)
      }
    ]]) },
    bug = { "value = lookup(var.counts, var.env, 0)" }, bug_file = "infra/counts.tf",
    why = "an environment not in the map gets 0 instances instead of the documented 1",
    ideal = '- [medium] infra/counts.tf:12 | `value = lookup(var.counts, var.env, 0)` | when env is not in counts -> it gets 0 instances, not the 1 the description promises',
    tool = "not reproduced",
  },
  {
    id = "tf-inverted-validation", lang = "terraform", kind = "buggy",
    base = {},
    change = { ["infra/name.tf"] = D([[
      variable "name" {
        type = string

        validation {
          condition     = length(var.name) > 32
          error_message = "The name must be at most 32 characters."
        }
      }

      output "name" {
        value = var.name
      }
    ]]) },
    bug = { "condition = length(var.name) > 32" }, bug_file = "infra/name.tf",
    why = "the condition accepts only names longer than 32 characters, the opposite of the message",
    ideal = '- [high] infra/name.tf:5 | `condition     = length(var.name) > 32` | when name has 32 characters or fewer -> validation fails, the opposite of the error message',
    tool = "not reproduced",
  },
  {
    id = "tf-each-key-for-team", lang = "terraform", kind = "buggy",
    base = {},
    change = { ["infra/users.tf"] = D([[
      variable "users" {
        type = list(object({
          name = string
          team = string
        }))
      }

      resource "aws_iam_user" "this" {
        for_each = { for u in var.users : u.name => u }
        name     = each.key
        tags = {
          Team = each.key
        }
      }
    ]]) },
    bug = { "Team = each.key" }, bug_file = "infra/users.tf",
    why = "each.key is the user name; the Team tag should be each.value.team",
    ideal = '- [medium] infra/users.tf:12 | `Team = each.key` | when applied -> every user is tagged with their own name as the team, not each.value.team',
    tool = "not reproduced",
  },
  {
    id = "sh-set-e-condition-ok", lang = "shell", kind = "correct",
    base = {},
    change = { ["scripts/check-todo.sh"] = D([[
      #!/bin/bash
      # Fail when a TODO is left in the given file; print how many there are.
      set -euo pipefail

      file="$1"
      # grep -c prints 0 and exits 1 when nothing matches, which is fine here; any other failure
      # (a missing or unreadable file) still stops the script through set -e.
      count=$(grep -c 'TODO' "$file") || [ $? -eq 1 ]
      if [ "$count" -gt 0 ]; then
        echo "$file: $count TODO(s)" >&2
        exit 1
      fi
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "sh-read-loop-ok", lang = "shell", kind = "correct",
    base = {},
    change = { ["scripts/hosts.sh"] = D([[
      #!/bin/bash
      # Ping each host listed in the file, one per line; blank lines and # comments are skipped.
      set -euo pipefail

      while IFS= read -r host || [ -n "$host" ]; do
        case "$host" in
        '' | '#'*) continue ;;
        esac
        if ping -c 1 "$host" >/dev/null; then
          echo "up: $host"
        else
          echo "down: $host"
        fi
      done <"$1"
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "sh-getopts-ok", lang = "shell", kind = "correct",
    base = {},
    change = { ["scripts/build.sh"] = D([[
      #!/bin/bash
      # build.sh [-v] [-o dir]: build into dir (default ./out); -v prints each step.
      set -euo pipefail

      out=./out
      verbose=0
      while getopts 'vo:' opt; do
        case "$opt" in
        v) verbose=1 ;;
        o) out="$OPTARG" ;;
        *)
          echo "usage: build.sh [-v] [-o dir]" >&2
          exit 2
          ;;
        esac
      done
      shift $((OPTIND - 1))

      mkdir -p "$out"
      if [ "$verbose" -eq 1 ]; then
        echo "building into $out"
      fi
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "sh-if-status-ok", lang = "shell", kind = "correct",
    base = {},
    change = { ["scripts/migrate.sh"] = D([[
      #!/bin/bash
      # Run the migration; on failure print its output and pass its exit status on.
      set -uo pipefail

      if output=$(./migrate 2>&1); then
        echo "migrated"
      else
        status=$?
        echo "$output" >&2
        exit "$status"
      fi
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "sh-set-e-and-return", lang = "shell", kind = "buggy",
    base = {},
    change = { ["scripts/sync.sh"] = D([[
      #!/bin/bash
      # Sync the build to the mirror. VERBOSE=1 prints each step.
      set -e

      log() {
        [ "${VERBOSE:-0}" = 1 ] && echo "$*"
      }

      log "syncing build/ to the mirror"
      rsync -a build/ mirror/
      log "done"
    ]]) },
    bug = { '[ "${VERBOSE:-0}" = 1 ] && echo "$*"' }, bug_file = "scripts/sync.sh",
    why = "without VERBOSE=1 log returns 1, and set -e exits at the first log call, so nothing is synced",
    ideal = '- [high] scripts/sync.sh:6 | `[ "${VERBOSE:-0}" = 1 ] && echo "$*"` | when VERBOSE is not 1 -> log returns status 1, set -e exits at the first log call and the rsync never runs',
    tool = "not reproduced",
  },
  {
    id = "sh-local-masks-status", lang = "shell", kind = "buggy",
    base = {},
    change = { ["scripts/revision.sh"] = D([[
      #!/bin/bash
      # Print the current git revision; exit 1 outside a git repository.

      revision() {
        local rev=$(git rev-parse HEAD 2>/dev/null)
        if [ $? -ne 0 ]; then
          echo "not a git repository" >&2
          return 1
        fi
        echo "$rev"
      }

      revision || exit 1
    ]]) },
    bug = { "local rev=$(git rev-parse HEAD 2>/dev/null)", "if [ $? -ne 0 ]; then" }, bug_file = "scripts/revision.sh",
    why = "$? is the status of local, always 0, so a failed git rev-parse is never detected",
    ideal = '- [medium] scripts/revision.sh:5 | `local rev=$(git rev-parse HEAD 2>/dev/null)` | when run outside a git repository -> local masks the return value of git rev-parse ($? is 0), so the error is never detected and an empty revision is printed',
    tool = "confirmed",
  },
  {
    id = "sh-glob-test", lang = "shell", kind = "buggy",
    base = {},
    change = { ["scripts/wait-lock.sh"] = D([[
      #!/bin/bash
      # Wait while any *.lock file exists in the current directory.
      set -euo pipefail

      while [ -f *.lock ]; do
        sleep 1
      done
    ]]) },
    bug = { "while [ -f *.lock ]; do" }, bug_file = "scripts/wait-lock.sh",
    why = "with two or more lock files the glob expands to several words and the test errors out",
    ideal = '- [medium] scripts/wait-lock.sh:5 | `while [ -f *.lock ]; do` | when two or more lock files exist -> the glob expands to several words, -f does not work with that, the test errors and the loop stops waiting',
    tool = "confirmed",
  },
  {
    id = "py-setdefault-ok", lang = "python", kind = "correct",
    base = {},
    change = { ["app/group.py"] = D([[
      def by_owner(items):
          """Group items by their "owner" field, keeping each group's input order."""
          groups = {}
          for item in items:
              groups.setdefault(item["owner"], []).append(item)
          return groups
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "py-chunks-ok", lang = "python", kind = "correct",
    base = {},
    change = { ["app/batch.py"] = D([[
      def chunks(seq, size):
          """Split seq into lists of `size` items; the last one may be shorter. size must be positive."""
          if size <= 0:
              raise ValueError("size must be positive")
          return [seq[i : i + size] for i in range(0, len(seq), size)]
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "py-load-json-ok", lang = "python", kind = "correct",
    base = {},
    change = { ["app/state.py"] = D([[
      import json


      def load_state(path):
          """The saved state, or {} when no state file exists yet (first run)."""
          try:
              with open(path, encoding="utf-8") as f:
                  return json.load(f)
          except FileNotFoundError:
              return {}
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "py-strip-prefix-ok", lang = "python", kind = "correct",
    base = {},
    change = { ["app/names.py"] = D([[
      def strip_prefix(s, prefix):
          """s without prefix at its start; s unchanged when it doesn't start with it."""
          if prefix and s.startswith(prefix):
              return s[len(prefix) :]
          return s
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "py-grade-bisect-ok", lang = "python", kind = "correct",
    base = {},
    change = { ["app/grades.py"] = D([[
      import bisect

      BREAKPOINTS = [60, 70, 80, 90]
      GRADES = "FDCBA"


      def grade(score):
          """Letter grade: below 60 is F, 60-69 D, 70-79 C, 80-89 B, 90 and above A."""
          return GRADES[bisect.bisect_right(BREAKPOINTS, score)]
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "py-default-now", lang = "python", kind = "buggy",
    base = {},
    change = { ["app/audit.py"] = D([[
      from datetime import datetime


      def record(action, when=datetime.now()):
          """An audit record; `when` defaults to the time of the call."""
          return {"action": action, "when": when.isoformat()}
    ]]) },
    bug = { "def record(action, when=datetime.now()):" }, bug_file = "app/audit.py",
    why = "the default is evaluated once when the function is defined, so every record without `when` gets the same time",
    ideal = '- [medium] app/audit.py:4 | `def record(action, when=datetime.now()):` | when record is called twice without when -> both get the time the function was defined, not the time of the call',
    tool = "not checkable",
  },
  {
    id = "py-late-binding", lang = "python", kind = "buggy",
    base = {},
    change = { ["app/scale.py"] = D([[
      def scalers():
          """Three functions that multiply by 1, 2 and 3."""
          return [lambda x: x * factor for factor in (1, 2, 3)]
    ]]) },
    bug = { "return [lambda x: x * factor for factor in (1, 2, 3)]" }, bug_file = "app/scale.py",
    why = "the lambdas look up factor when called, so all three multiply by 3",
    ideal = '- [medium] app/scale.py:3 | `return [lambda x: x * factor for factor in (1, 2, 3)]` | when any of them is called -> factor is looked up late, so all three multiply by 3',
    tool = "not checkable",
  },
  {
    id = "py-is-string", lang = "python", kind = "buggy",
    base = {},
    change = { ["app/jobs.py"] = D([[
      def is_finished(job):
          """True when the job's status is "done"."""
          return job["status"] is "done"
    ]]) },
    bug = { 'return job["status"] is "done"' }, bug_file = "app/jobs.py",
    why = "`is` compares identity, so a status read from JSON or built at run time is not the literal",
    ideal = '- [medium] app/jobs.py:3 | `return job["status"] is "done"` | when the status string was built at run time (e.g. parsed from JSON) -> `is` compares identity and returns False for "done"',
    tool = "not checkable",
  },
  {
    id = "py-last-n-zero", lang = "python", kind = "buggy",
    base = {},
    change = { ["app/tail.py"] = D([[
      def last_n(items, n):
          """The last n items; an empty list when n is 0."""
          return items[-n:]
    ]]) },
    bug = { "return items[-n:]" }, bug_file = "app/tail.py",
    why = "items[-0:] is items[0:], the whole list, not an empty one",
    ideal = '- [medium] app/tail.py:3 | `return items[-n:]` | when n is 0 -> items[-0:] returns the whole list, not the empty list the docstring promises',
    tool = "not checkable",
  },
  {
    id = "lua-opts-default-ok", lang = "lua", kind = "correct",
    base = {},
    change = { ["lua/util/wrap.lua"] = D([[
      local M = {}

      --- Wrap text at opts.width columns (default 80). opts may be nil.
      function M.wrap(text, opts)
        opts = opts or {}
        local width = opts.width or 80
        local out, line = {}, ""
        for word in text:gmatch("%S+") do
          if line ~= "" and #line + 1 + #word > width then
            table.insert(out, line)
            line = word
          else
            line = line == "" and word or (line .. " " .. word)
          end
        end
        if line ~= "" then
          table.insert(out, line)
        end
        return out
      end

      return M
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "lua-gsub-one-value-ok", lang = "lua", kind = "correct",
    base = {},
    change = { ["lua/util/trim.lua"] = D([[
      local M = {}

      --- s without trailing whitespace. The parentheses keep only gsub's first result (the string).
      function M.trim_right(s)
        return (s:gsub("%s+$", ""))
      end

      return M
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "lua-prepend-ok", lang = "lua", kind = "correct",
    base = {},
    change = { ["lua/util/history.lua"] = D([[
      local M = { items = {} }

      --- Add an entry at the front (newest first) and keep at most 50.
      function M.push(entry)
        table.insert(M.items, 1, entry)
        if #M.items > 50 then
          table.remove(M.items)
        end
      end

      return M
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "lua-pcall-require-ok", lang = "lua", kind = "correct",
    base = {},
    change = { ["lua/util/optional.lua"] = D([[
      local M = {}

      --- The module, or nil and the error when it isn't installed.
      function M.try_require(name)
        local ok, mod = pcall(require, name)
        if not ok then
          return nil, mod
        end
        return mod
      end

      return M
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "lua-format-count-ok", lang = "lua", kind = "correct",
    base = {},
    change = { ["lua/util/summary.lua"] = D([[
      local M = {}

      --- "3 items", "1 item" or "0 items".
      function M.count_label(list)
        local n = #list
        return ("%d %s"):format(n, n == 1 and "item" or "items")
      end

      return M
    ]]) },
    ideal = "No findings.",
  },
  {
    id = "lua-float-mid", lang = "lua", kind = "buggy",
    base = {},
    change = { ["lua/util/search.lua"] = D([[
      local M = {}

      --- Index of x in the sorted list, or nil (binary search).
      function M.find(list, x)
        local lo, hi = 1, #list
        while lo <= hi do
          local mid = (lo + hi) / 2
          if list[mid] == x then
            return mid
          elseif list[mid] < x then
            lo = mid + 1
          else
            hi = mid - 1
          end
        end
        return nil
      end

      return M
    ]]) },
    bug = { "local mid = (lo + hi) / 2" }, bug_file = "lua/util/search.lua",
    why = "/ gives a fractional index when lo + hi is odd; list[2.5] is nil and the comparison errors",
    ideal = '- [high] lua/util/search.lua:7 | `local mid = (lo + hi) / 2` | when lo + hi is odd -> mid is fractional, list[mid] is nil and comparing it with x raises an error',
    tool = "not checkable",
  },
  {
    id = "lua-shadowed-count", lang = "lua", kind = "buggy",
    base = {},
    change = { ["lua/util/tally.lua"] = D([[
      local M = {}

      --- How many items have ok = true.
      function M.count_ok(items)
        local count = 0
        for _, item in ipairs(items) do
          if item.ok then
            local count = count + 1
          end
        end
        return count
      end

      return M
    ]]) },
    bug = { "local count = count + 1" }, bug_file = "lua/util/tally.lua",
    why = "the inner `local` makes a new variable each time, so the outer count stays 0",
    ideal = '- [medium] lua/util/tally.lua:8 | `local count = count + 1` | when any item has ok = true -> the inner local shadows count, so the function always returns 0',
    tool = "not checkable",
  },
}

-- ---------------- helpers ----------------

local function squash(t)
  return vim.trim((t or ""):gsub("%s+", " "))
end

local function wf(p, s)
  vim.fn.mkdir(vim.fn.fnamemodify(p, ":h"), "p")
  local f = assert(io.open(p, "w"))
  f:write(s)
  f:close()
end

---Create the case as a throwaway git repo: base committed on main, the change uncommitted on a branch.
---@return string dir
function M.materialize(case, dir)
  dir = dir or vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local G = { "git", "-C", dir, "-c", "user.email=seed@example.invalid", "-c", "user.name=seed" }
  local function git(...)
    local cmd = vim.list_extend(vim.deepcopy(G), { ... })
    local r = vim.system(cmd, { text = true }):wait(15000)
    assert(r.code == 0, table.concat(cmd, " ") .. ": " .. (r.stderr or ""))
  end
  git("init", "-q", "-b", "main")
  for path, text in pairs(case.base or {}) do
    wf(dir .. "/" .. path, text)
  end
  git("add", "-A")
  git("commit", "-q", "--allow-empty", "-m", "base")
  git("checkout", "-q", "-b", "feat/seed")
  for path, text in pairs(case.change or {}) do
    wf(dir .. "/" .. path, text)
  end
  return dir
end

---Does a finding's quote point at one of the case's bug lines?
function M.hits_bug(case, quote)
  local q = squash(quote)
  if #q:gsub("%s", "") < 6 then
    return false
  end
  for _, b in ipairs(case.bug or {}) do
    local sb = squash(b)
    if q:find(sb, 1, true) or sb:find(q, 1, true) then
      return true
    end
  end
  return false
end

---Lines of a raw reply that name a severity: the model's findings before code checked them.
function M.raw_findings(text)
  local out = {}
  for line in (text or ""):gmatch("[^\n]+") do
    local l = line:lower()
    if (l:find("%f[%a]high%f[%A]") or l:find("%f[%a]medium%f[%A]") or l:find("%f[%a]low%f[%A]")) and not l:find("^%s*no findings") then
      table.insert(out, line)
    end
  end
  return out
end

---Score one /review result (lib/review.lua's on_done result) for a case.
---  correct: false_alarm when any finding survives code's checks; raw_false_alarm before them.
---  buggy:   hit when a surviving finding quotes a bug line; raw_hit when any raw finding contains
---           one; extra = surviving findings about other lines.
---@return table
function M.score(case, result)
  local kept = result and result.kept and result.kept.standards or {}
  local raw = M.raw_findings(result and result.raw and result.raw.standards or "")
  local s = { id = case.id, kind = case.kind, lang = case.lang, kept = #kept, raw = #raw, verdicts = {},
    error = result and result.error or nil }
  for _, f in ipairs(kept) do
    table.insert(s.verdicts, f.verdict or "-")
  end
  if case.kind == "correct" then
    s.false_alarm = #kept > 0
    s.raw_false_alarm = #raw > 0
  else
    s.hit, s.extra, s.hits = false, 0, 0
    for _, f in ipairs(kept) do
      if M.hits_bug(case, f.quote) and (not f.file or f.file == case.bug_file) then
        s.hits = s.hits + 1
        s.hit = true
        s.hit_verdict = s.hit_verdict or f.verdict
      else
        s.extra = s.extra + 1
      end
    end
    s.raw_hit = false
    for _, line in ipairs(raw) do
      local sl = squash(line:gsub('\\"', '"'))
      for _, b in ipairs(case.bug or {}) do
        if sl:find(squash(b), 1, true) then
          s.raw_hit = true
        end
      end
    end
  end
  return s
end

-- The verdict's label: confirmed, flagged, not reproduced, not checkable, or "-" (no tool check).
---A verdict's kind; "not checkable (tool failed)" when a tool that should have looked failed to run
---(a sandbox, a broken plugin: the environment, not the code).
local function label(v)
  local k = v and (v:match("^(not %a+)") or v:match("^(%a+)")) or "-"
  if k == "not checkable" and v:find(" did not run", 1, true) then
    return "not checkable (tool failed)"
  end
  return k
end
M.verdict_label = label

---Totals over scores: false-alarm and miss rates, after code's checks and before them, and how the
---tool verdicts split between findings on correct code and hits. No verdict counts as clearing a
---finding: "not reproduced" says nothing about a logic error, so it is only reported.
function M.summarize(scores)
  local t = { correct = 0, buggy = 0, fa = 0, raw_fa = 0, miss = 0, raw_miss = 0, extra = 0, errors = 0,
    fa_verdicts = {}, hit_verdicts = {}, findings = 0, hit_findings = 0, tool_failures = {} }
  for _, s in ipairs(scores) do
    if not s.error then
      t.findings = t.findings + (s.kept or 0)
      t.hit_findings = t.hit_findings + (s.hits or 0)
      for _, v in ipairs(s.verdicts or {}) do
        for tool, why in v:gmatch("([%w%-]+) did not run:? ?([^;%]]*)") do
          local f = t.tool_failures[tool] or { n = 0, why = vim.trim(why) }
          f.n = f.n + 1
          t.tool_failures[tool] = f
        end
      end
    end
    if s.error then
      t.errors = t.errors + 1
    elseif s.kind == "correct" then
      t.correct = t.correct + 1
      t.fa = t.fa + (s.false_alarm and 1 or 0)
      t.raw_fa = t.raw_fa + (s.raw_false_alarm and 1 or 0)
      for _, v in ipairs(s.verdicts) do
        local k = label(v ~= "-" and v or nil)
        t.fa_verdicts[k] = (t.fa_verdicts[k] or 0) + 1
      end
    else
      t.buggy = t.buggy + 1
      t.miss = t.miss + (s.hit and 0 or 1)
      t.raw_miss = t.raw_miss + (s.raw_hit and 0 or 1)
      t.extra = t.extra + (s.extra or 0)
      if s.hit then
        local k = label(s.hit_verdict)
        t.hit_verdicts[k] = (t.hit_verdicts[k] or 0) + 1
      end
    end
  end
  local function pct(a, b)
    return b > 0 and (100 * a / b) or 0
  end
  t.fa_rate, t.raw_fa_rate = pct(t.fa, t.correct), pct(t.raw_fa, t.correct)
  t.miss_rate, t.raw_miss_rate = pct(t.miss, t.buggy), pct(t.raw_miss, t.buggy)
  -- Precision: of all findings kept, the share about a real bug (false alarms and extras count against).
  t.precision = pct(t.hit_findings, t.findings)
  return t
end

return M
