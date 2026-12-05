# nvim-local in Terraform / IaC projects

Two optional files in a project's `.ai/` folder make nvim-local's checks useful for Terraform:
`.ai/test-command` (run by code at each handoff, before `/implement` and before `/review`) and
`.ai/standards.md` (what `/review` checks the diff against).

## Built in: schema lookup and a check after each turn

Nothing to set up for these two; they need the providers downloaded once (`terraform init -backend=false`
in the root module, which needs the network).

- **`terraform_schema` tool.** The model can look up the real arguments and nested blocks of any resource
  or data source (`aws_s3_bucket_versioning`, `kind = "data"`, or one nested block with
  `block = "rule.statement"`), from the provider version in the project's `.terraform/providers`. The
  version comes from the root module holding the `.tf` file you last worked on, else the project root,
  else the version a `.terraform.lock.hcl` pins, else the newest (root modules up to three folders down
  count). Nested attributes (`rules = [{ ... }]`) are shown as arguments with their members, not as
  blocks. A misspelt type gets the closest real names; the same lookup three times in one message is
  refused. It is read-only and needs no approval. The first lookup
  for a provider version builds a cache in `~/.cache/nvim-local/local-ai/tf-schema/` (15-20 s for
  hashicorp/aws, offline, in a scratch folder: the project's own `.terraform` and backend are not touched);
  later lookups read one small file.
- **Terraform check after each turn.** When a turn edits `.tf` or `.tfvars` files, code runs
  `terraform fmt -check` on each edited file (it catches syntax errors) and `terraform validate` in its
  folder. Errors go back to the model as one message, at most three rounds per message of yours, telling
  it to use `terraform_schema`. Each error names the block it sits in (`in resource "aws_lb_listener" "http"
  > default_action`) and, for an unexpected argument or block, where the provider does allow that name
  (`valid only inside: default_action > redirect`), from the schema cache when it is already built.
  Errors in files it didn't edit are sent once per message of yours, marked as possibly older than the
  change. Formatting-only findings, a folder that needs `terraform init` first (a child module, a partial
  init), a `required_version` the installed Terraform does not meet, and a turn that hands the chat off
  only show a notice. Edits from a turn that was skipped (stopped, or a test phase) are checked at the
  next turn. Both commands are read-only: no state, backend or network. It stays
  out of `/implement`'s way while that writes its test, and when `.ai/test-command` will run anyway.

**Trust.** Both features run Terraform with the provider plugins already in the project's
`.terraform/providers`: `providers schema` and `validate` start those plugin binaries, without asking.
That is the same code `terraform plan` would run, but it happens as soon as the model edits a `.tf` file
or calls the tool. The plugin hashes in `.terraform.lock.hcl` are not checked (a lock committed from
another OS holds other hashes). Only use these in projects whose `.terraform` you initialised yourself
from a trusted lock file. For any other checkout, turn both off first with
`:let g:local_ai_terraform = v:false` (or set `vim.g.local_ai_terraform = false` in your config; then
the tool answers that it is off and no check runs), or delete its `.terraform` folder.

## `.ai/test-command`

How nvim-local reads it:

- The **first non-empty line that doesn't start with `#`** is the command. It runs with `sh -c` from the
  project root, with a **60-second timeout**.
- It must **not be tracked by git** (a tracked one came with the repo and is refused). Add `.ai/test-command`
  to `.gitignore`; the README has the full ignore list.
- Keep it offline and read-only: no `plan`, `apply`, `import` or state commands, and nothing that needs cloud
  credentials.

Recommended for a Terraform root module:

```sh
# fmt + validate, no backend, no credentials. Run `terraform init -backend=false` once by hand first:
# the first init downloads providers and can take longer than the 60-second limit.
terraform fmt -check -recursive && terraform init -backend=false -input=false >/dev/null && terraform validate -no-color
```

Notes:

- `terraform validate` needs an initialised directory; `-backend=false` initialises providers and modules
  without touching remote state.
- With TFLint installed, append `&& tflint --recursive` (slower; keep the total under 60 seconds).
- Keep the word `check` (from `fmt -check`) or `test` in the command: nvim-local uses those words to recognise a
  test run when the model runs the same command itself.
- A repo with several root modules: point the command at the one you're working in
  (e.g. `cd envs/staging && terraform validate -no-color`), or chain them with `&&`.

## `.ai/standards.md`

`/review` checks the diff against this file (the first ~5,000 characters are used). A starting point for
Terraform / IaC repos; adjust to the project:

```markdown
# Review standards (Terraform / IaC)

## Correctness
- `terraform fmt` clean; `terraform validate` passes.
- No hard-coded account IDs, regions, ARNs or resource IDs that should come from variables, data sources
  or remote state outputs.
- Every new variable has a type and a description; sensitive inputs are marked `sensitive = true`.
- `for_each` over maps/sets keyed by stable names, not `count` over lists whose order can change.
- No `depends_on` where a reference would express the dependency.

## Safety
- No change silently replaces or destroys a stateful resource (databases, buckets, KMS keys, DNS zones).
  Renames use `moved` blocks (Terraform >= 1.1) or a documented `terraform state mv`.
- `lifecycle { prevent_destroy = true }` stays on stateful resources.
- `ignore_changes` only with a comment saying why.
- No secrets in code, variables' defaults, outputs or `.tfvars` committed to git.

## Security
- IAM policies grant the minimum actions on the narrowest resources; no `"*"` actions or resources without
  a comment justifying it.
- S3 buckets: encryption on, public access blocked (or a restrictive bucket policy where blocks aren't
  allowed), versioning on for anything holding state or backups.
- Security groups: no `0.0.0.0/0` ingress except on intended public load balancer ports.

## Versions
- Provider and module versions pinned (exact or `~>`); module sources pinned to a tag or commit.
- Required Terraform version stated in `versions.tf` and matching the version the repo is applied with.

## Style
- Resource names in snake_case, describing the role, not the type (`aws_s3_bucket.logs`, not `.bucket1`).
- Tags applied consistently (provider `default_tags` where available).
```

## Known limit

nvim-local's "code changed since the last passing test" evidence check knows common programming-language
file types but not `.tf`, `.tfvars` or `.hcl`, so edits to those files don't require a passing test run before
a plan step is marked done. The `.ai/test-command` above still runs at every handoff and before `/review`.
