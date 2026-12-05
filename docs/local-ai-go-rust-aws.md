# nvim-local in Go, Rust and AWS projects

All of this is built in and runs offline: nothing is downloaded or installed, and no AWS API is called.

## A check after each turn (Go, Rust, Terraform)

When a chat turn edits `.go`, `.rs` or `.tf` files, code runs the compiler and sends the errors back to the
model as one message (`lib/check_loop.lua`, shared by all three):

- **Go** (`lib/go_check.lua`): `go build` in each edited package, then `go vet` in each package that builds.
  When an error names something that doesn't exist (`undefined: types.RolloutStateFailed`, an unknown field
  or method, wrong call arguments), code looks it up with `go doc` and adds the real declarations and the
  closest real names to the message (at most 3 lookups, once per message of yours). Runs with
  `GOPROXY=off` and `GOTOOLCHAIN=local`: a module that isn't in the module cache is reported, not
  downloaded. Turn it off with `vim.g.local_ai_go_check = false`.
- **Rust** (`lib/rust_check.lua`): `cargo check --offline --locked --all-targets` in each edited crate.
  Errors only (warnings are counted, not sent), with the compiler's labels and help suggestions; the same
  error in many places is one line with its other places. A crate without `Cargo.lock` is skipped with a
  note (run `cargo generate-lockfile` once). `cargo` is found on `PATH`, else in the newest
  `~/.rustup/toolchains/stable-*`. Turn it off with `vim.g.local_ai_rust_check = false`.
- **Terraform**: see `docs/local-ai-terraform.md`.

Each check sends at most 3 rounds per message of yours. When the same errors come back 3 times in a row,
code stops and shows them to you instead, because another round rarely fixes them. In the 2026-12-03 eval, 1 of 5
rounds after a repeat passed. Errors in files the turn didn't edit are marked as possibly older than the
change. In `/implement` the test check owns the turn while the test is being written or awaits your approval, and
also afterwards when the project has a test command (a build error then shows up as a failing test run);
these checks skip those turns.

`cargo test` and `go test` failures in `/implement` are named by test (`test parse_quoted ... FAILED`,
`--- FAIL: TestX`), and cargo's warning blocks are dropped from the repair message so the panics fit.

## `/review`

Besides your standards and the spec, `/review` checks findings in Go files with `go vet` (and
`staticcheck` when installed), in Rust files with `cargo clippy`, and IAM policies with an offline check in
code (`lib/iam_check.lua`): policy JSON files, `data "aws_iam_policy_document"` and `jsonencode({ Statement
= ... })`. The IAM check reports what it can tell for certain without AWS's action catalogue:

- an account-level action (`ecr:GetAuthorizationToken`, `sts:GetCallerIdentity`, `ec2:Describe*`, ...)
  scoped to an ARN: the policy is valid but the call is denied;
- malformed ARNs, and S3 bucket or object ARNs with a region or account;
- Allow with `"*"` or `"<service>:*"` actions.

It does not check whether an action name exists.

## Architecture: `/design` and `/design-review`

- `/design <question>` decides one architecture or AWS infrastructure question. Code gathers the facts:
  the stack (from the repo's files), a file list, earlier ADRs, the `/grill` record, the glossary and the
  newest spec. The model replies with an ADR: context, 2-3 options, the decision, a Mermaid flowchart, the
  consequences and numbered build steps. For AWS designs it must also give the region, AZ count, where
  secrets live, egress and any service limits it relies on. Code saves it to `.ai/adrs/<n>-<slug>.md`,
  quotes Mermaid labels that contain `( )` so they render, and names any missing sections. If you ask for
  changes in the same chat, the reply replaces that file.
- `/design-review [file]` checks a design (default: the newest ADR) against a checklist: whether it meets its own stated requirements, region-bound
  services, hard limits, single points of failure, egress, secrets and access. Code first reports what it can tell for
  certain: a CloudFront ACM certificate, a CloudFront WAF web ACL or a Lambda@Edge function outside us-east-1.
  Each of the model's findings must quote the design. Code marks any quote it can't find in the design. The
  review is saved to `.ai/design-reviews/`.
