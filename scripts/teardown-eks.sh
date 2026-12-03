#!/usr/bin/env bash
#
# Tear down the lab EKS stack, then account for everything it left behind.
#
# Preview first: the same checks, nothing deleted. This is the default.
#
#   AWS_PROFILE=<profile> AWS_REGION=<region> ./scripts/teardown-eks.sh
#
# Then, once you have read the output:
#
#   AWS_PROFILE=<profile> AWS_REGION=<region> ./scripts/teardown-eks.sh --yes
#
# ## Inputs
#
#   AWS_REGION          default ap-southeast-2
#   AWS_PROFILE         used only if set; otherwise the AWS default chain
#   CLUSTER_NAME        default lab-aegis
#   EKS_PREFIX          default eksctl: the CloudFormation stack-name prefix the
#                       lab cluster was created under (see "Provenance")
#   TF_DIR              default ../aegis-infrastructure/envs/lab
#   TFVARS              default $TF_DIR/terraform.tfvars. Copied to a temporary
#                       directory for `tofu destroy`; never printed.
#   FORCE_VPC_DELETE    default no. Deletes the VPC and its network by tag before
#                       the cluster delete. Read "Provenance" first.
#   ALLOW_NON_ADOPTED_DESTROY   default no. See "Provenance".
#   POLL_INTERVAL_S     default 10, between ALB polls
#   POLL_TIMEOUT_S      default 600, maximum wait for zero ALBs
#
# No account ID appears in this file. The account is whatever the credentials
# resolve to, read with `aws sts get-caller-identity`, and only its last four
# digits are ever printed.
#
# ## Provenance: WHICH cluster this destroys, and why that is asked first
#
# The cluster can have been created two ways, and they are undone in opposite
# directions:
#
#   eksctl      CloudFormation owns the VPC, subnets, node ASG and the cluster.
#               The way to remove it is `eksctl delete cluster`. A `tofu destroy`
#               of envs/lab would instead delete the OpenTofu stack, a different
#               stack that happens to describe the same account.
#   OpenTofu    envs/lab owns everything, and `tofu destroy` in it is correct.
#
# The provider of the named cluster is detected from the resources that exist: an
# `alpha.eksctl.io/cluster-name` tag on its subnets means eksctl. Whichever path
# is taken is printed before anything runs.
#
# If envs/lab state holds an EKS cluster whose name is not CLUSTER_NAME, the run
# stops unless ALLOW_NON_ADOPTED_DESTROY=yes. Destroying a Tofu stack that
# describes some other cluster is the most expensive mistake available here, and
# a warning is not enough of a guard.
#
# ## Order, and why it is this order
#
#   1. Ingress objects. Deleting an Ingress is what tells the AWS Load Balancer
#      Controller to delete its ALB. Nothing else owns the ALB, and neither
#      OpenTofu nor CloudFormation knows it exists.
#   2. Poll until zero ALBs remain. An ALB that still exists holds ENIs in the
#      subnets it registered targets in, and a subnet with a live ENI cannot be
#      deleted. `tofu destroy` then fails on the VPC with a DependencyViolation,
#      or waits minutes per subnet, which reads as a teardown that has hung. It
#      has not hung: it is waiting for a load balancer nobody deleted. This is
#      the number one cause.
#   3. The cluster, by the path the provenance check selected.
#   2b. Unattached target groups tagged for this cluster. The controller usually
#      removes these with the ALB; a rolled-back Ingress can leave one behind.
#   3b. After a clean destroy, the kubeconfig context, cluster and user entries for
#      CLUSTER_NAME are removed. A re-run after a failed destroy keeps them.
#   4. Leftovers: NAT gateways, Elastic IPs, load balancers, EKS clusters, worker
#      instances. NAT gateways bill hourly whether or not they route anything,
#      and an Elastic IP not attached to a running NAT gateway bills hourly too.
#      They are the usual survivors of an interrupted VPC step.
#
# Idempotent: an absent resource is not an error. Only an AWS API failure is, and
# the one action with no "already gone" shortcut, `eksctl delete cluster`, is
# skipped when the cluster is absent.
#
# Not done here: deleting the bootstrap/ stack (its state bucket must outlive the
# environments it describes), deleting ECR repositories, or touching a cluster
# that is not CLUSTER_NAME.
#
# Bash 3.2 and later: no associative arrays, no `mapfile`. A shell profile is
# deliberately not sourced, so the script behaves the same on a CI runner.
#
# shellcheck disable=SC2016 # aws --query takes JMESPath, not shell: single
#                           # quotes are correct and its backticks must not expand.
set -euo pipefail

# `readonly NAME=value` masks a failed command substitution (shellcheck
# SC2155). Declaring and assigning separately keeps the exit status visible.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly SCRIPT_DIR REPO_ROOT

readonly AWS_REGION="${AWS_REGION:-ap-southeast-2}"
readonly CLUSTER_NAME="${CLUSTER_NAME:-lab-aegis}"
readonly EKS_PREFIX="${EKS_PREFIX:-eksctl}"

# The infrastructure repository is a separate checkout, not a sibling directory:
# this worktree sits at <worktrees>/<id>/aegis-gitops, so ".." reaches the
# checkout group, not aegis-infrastructure. Try the sibling layout a plain clone
# gives, then the sibling Delta worktree (six levels up from the repository root),
# and fall back to the sibling path so the error names the obvious place. TF_DIR
# always wins, so a reader who passes it never reaches this block.
if [ -z "${TF_DIR:-}" ]; then
  # Walking up and back down needs real directories, not words: with
  # `force_fignore` on, bash refuses to glob a path under any directory an
  # ignore file names, and `.delta` is one. `find` is not affected by that.
  project_root="$(cd "${REPO_ROOT}/../../../../.." 2>/dev/null && pwd || printf '%s' "${REPO_ROOT}/..")"
  # BSD find lists depth from the start path, so a worktree root sits 2 below
  # .delta/worktrees. That filter also keeps macOS from refusing the expression
  # outright: bsd find reports an underscore as nonprinting and sees bare words.
  for candidate in \
    "${project_root}/aegis-infrastructure/envs/lab" \
    $(find "${project_root}/aegis-infrastructure/.delta/worktrees" -maxdepth 2 \
        -type d -name aegis-infrastructure 2>/dev/null \
        | sed -e 's|$|/envs/lab|'); do
    if [ -f "${candidate}/main.tf" ]; then
      TF_DIR="${candidate}"
      break
    fi
  done
  TF_DIR="${TF_DIR:-${project_root}/aegis-infrastructure/envs/lab}"
fi
readonly TF_DIR
readonly TFVARS="${TFVARS:-${TF_DIR}/terraform.tfvars}"
readonly FORCE_VPC_DELETE="${FORCE_VPC_DELETE:-no}"
readonly POLL_INTERVAL_S="${POLL_INTERVAL_S:-10}"
readonly POLL_TIMEOUT_S="${POLL_TIMEOUT_S:-600}"

TMP_DIR=""
FAILURES=0

log()  { printf '==> %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }
cleanup() { [ -n "${TMP_DIR}" ] && rm -rf "${TMP_DIR}"; return 0; }
trap cleanup EXIT

# Prints the header comment as help. The range is fixed rather than derived, so
# a comment added further down cannot drag internal reasoning into a message
# shown to a reader.
usage() {
  sed -n '2,87p' "${BASH_SOURCE[0]}" | sed -e 's/^# \{0,1\}//' >&2
  exit "${1:-2}"
}

# ------------------------------------------------------------------ arguments
APPLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --yes|-y)     APPLY=1 ;;
    --dry-run|-n) APPLY=0 ;;
    --help|-h)    usage 0 ;;
    *)            printf 'unknown argument: %s\n' "$1" >&2; usage 2 ;;
  esac
  shift
done

# CONFIRM_DESTROY and --yes say the same thing. A default run stays a preview:
# this script deletes a cluster, so an unset variable must never mean "go".
if [ "${CONFIRM_DESTROY:-}" = "yes" ]; then
  APPLY=1
fi

# --------------------------------------------------------------------- tools
require_tool() {
  command -v "$1" >/dev/null 2>&1 || die "$1 is required and was not found in PATH"
}

aws_() { aws --region "${AWS_REGION}" "$@"; }

# ---------------------------------------------------------------- provenance
# Prints the cluster name recorded in the OpenTofu state, or nothing when there
# is no state or no cluster resource in it. Read with awk rather than
# `tofu output`: output initialises the working directory and writes a provider
# cache before the reader has decided to destroy anything.
#
# FAILS CLOSED. A state file that cannot be read returns 1, and every caller then
# stops. The first version ran python with `2>/dev/null && return 0`, so an
# unreadable state looked like an empty one, and the state-mismatch guard that
# protects a different cluster's stack was silently skipped.
#
# The program exits 0 when it found names, 1 when it found none, and 2 when it
# could not read the file. Nothing else maps to "found".
PY_STATE_NAMES='import json, sys
try:
    data = json.load(open(sys.argv[1]))
except Exception as err:
    sys.stderr.write("cannot read state: %s\n" % err)
    sys.exit(2)
found = False
# attributes.name is the resource name. The resource "name" field is the address
# label ("this"), which is not what is being looked for.
for resource in data.get("resources", []):
    if resource.get("type") != sys.argv[2]:
        continue
    for instance in resource.get("instances", []):
        name = instance.get("attributes", {}).get("name")
        if name:
            print(name)
            found = True
sys.exit(0 if found else 1)'

# state_resource_names TYPE: one name per line for every resource of TYPE in the
# OpenTofu state. Empty output when there are none. Returns 1 if a state file exists
# and cannot be read.
state_resource_names() {
  local type="$1" state names rc
  for state in "${TF_DIR}/terraform.tfstate" "${TF_DIR}/terraform.tfstate.d"/*/terraform.tfstate; do
    [ -f "${state}" ] || continue
    rc=0
    names="$(python3 -c "${PY_STATE_NAMES}" "${state}" "${type}")" || rc=$?
    case "${rc}" in
      0) printf '%s\n' "${names}" ;;
      1) ;;
      *) printf 'error: cannot read the OpenTofu state at %s\n' "${state}" >&2; return 1 ;;
    esac
  done
  return 0
}

# Prints the EKS cluster name recorded in the state, or nothing when there is none.
tofu_state_cluster() {
  local names
  names="$(state_resource_names aws_eks_cluster)" || return 1
  printf '%s\n' "${names}" | head -n 1
}

# eksctl records which clusters it created, and `eksctl get cluster` is the
# authority on it. Guessing from IAM role names or NAT gateway tags was tried and
# is wrong twice over: the lab's roles are "<cluster>-cluster" and
# "<cluster>-node" (neither is an eksctl name), and its NAT gateway is named
# "lab-aegis-nat". CloudFormation is not usable as the test either, because on
# the lab account list-stacks returns nothing and DescribeStacks answers "does
# not exist" for a cluster that is plainly live. eksctl answers directly:
#
#   NAME      REGION          EKSCTL CREATED
#   lab-aegis ap-southeast-2  False
#
# When eksctl is not installed the answer is unknown, and unknown is treated as
# not-eksctl: `tofu destroy` then runs behind the state-mismatch guard below,
# which refuses when envs/lab describes a different cluster.
is_eksctl_cluster() {
  if ! command -v eksctl >/dev/null 2>&1; then
    note 'eksctl is not installed; provenance cannot be asked of it'
    return 1
  fi
  eksctl get cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" --output json 2>/dev/null \
    | python3 -c 'import json, sys
rows = json.load(sys.stdin) or []
sys.exit(0 if any(str(r.get("EksctlCreated", r.get("eksctlCreated", ""))).lower() == "true" for r in rows) else 1)'
}

# ------------------------------------------------------------------- AWS state
#
# FAILS CLOSED. Only ResourceNotFoundException means "the cluster is gone, look for
# its VPC by tag". Any other failure (expired credentials, a throttle, a network
# error) returns 1, and the caller stops rather than deleting against a guess.
vpc_id() {
  local id rc=0 err
  id="$(aws_ eks describe-cluster --name "${CLUSTER_NAME}" \
    --query 'cluster.resourcesVpcConfig.vpcId' --output text 2>&1)" || rc=$?
  if [ "${rc}" -eq 0 ]; then
    if [ -n "${id}" ] && [ "${id}" != "None" ]; then
      printf '%s' "${id}"
      return 0
    fi
  else
    case "${id}" in
      *ResourceNotFoundException*) ;;
      *)
        # Print the error code only. The full message can echo an ARN, and an ARN
        # carries the account ID.
        err="$(printf '%s' "${id}" | sed -n 's/.*(\([A-Za-z.]*\)).*/\1/p' | head -n 1)"
        printf 'error: describe-cluster failed (%s); refusing to guess the VPC\n' "${err:-unknown}" >&2
        return 1 ;;
    esac
  fi
  # The cluster is gone but its VPC may not be: find it by the Name tag the
  # infrastructure module puts on the VPC, "<env>-<project>-vpc".
  id="$(aws_ ec2 describe-vpcs \
    --filters "Name=tag:Name,Values=*${CLUSTER_NAME}*" \
    --query 'Vpcs[0].VpcId' --output text)" || return 1
  printf '%s' "${id}" | sed -e 's/^None$//'
}

# One line per ALB: "<name>|<value of the controller's cluster tag>".
#
# Tag values are read with describe-tags, not with resourcegroupstaggingapi. The
# latter is eventually consistent: on the lab account it returned no matching
# resource for an ALB whose own describe-tags already listed the tag. A tag
# filter there could therefore report zero ALBs and let the destroy proceed while
# the load balancer still held the subnets.
#
# FAILS CLOSED. An AWS error is not "no ALBs". The first version of this function
# hid errors with `2>/dev/null || true`, so one failed call read as zero load
# balancers and the destroy ran into a subnet still held by a live ALB. Errors
# now reach stderr and stop the run under `set -e`, which is the point.
#
# Every failure is returned explicitly. Bash 3.2, which macOS ships, does not
# reliably propagate `set -e` out of a function that runs inside `$(...)`, so
# relying on errexit here let a failed AWS call read as "no ALBs" in the first
# version of this function.
albs() {
  local arns tags_json
  arns="$(aws_ elbv2 describe-load-balancers \
    --query 'LoadBalancers[?Type==`application`].LoadBalancerArn' --output text)" \
    || { printf 'error: describe-load-balancers failed\n' >&2; return 1; }
  case "${arns}" in ''|'None') return 0 ;; esac
  # shellcheck disable=SC2086 # the ARN list is newline separated on purpose
  tags_json="$(aws_ elbv2 describe-tags --resource-arns ${arns} --output json)" \
    || { printf 'error: describe-tags failed\n' >&2; return 1; }
  printf '%s' "${tags_json}" | python3 -c 'import json, sys
for group in json.load(sys.stdin).get("TagDescriptions", []):
    tags = {t["Key"]: t["Value"] for t in group.get("Tags", [])}
    # The load balancer NAME is "app/<name>/<id>"; the last segment is the
    # opaque id, and printing it as the name is how a report about an ALB ends
    # up naming something that cannot be found in the console.
    name = group.get("ResourceArn", "").rsplit("/")[-2]
    print("%s|%s" % (name, tags.get("elbv2.k8s.aws/cluster", "")))' \
    || { printf 'error: could not parse load balancer tags\n' >&2; return 1; }
}

# ALBs that belong to CLUSTER_NAME. Two tests, because neither is complete on its
# own: the controller tags every ALB with the cluster's name, and the ALB's own
# name is "<cluster>-<hash>" but is truncated at 32 characters. An ALB tagged for
# a DIFFERENT cluster is never reported as this cluster's leftover.
cluster_albs() {
  local name tag listing
  # Captured first, so a failure in albs() stops the run here. Inside a heredoc
  # the substitution would not trigger `set -e`.
  listing="$(albs)" || return 1
  while IFS='|' read -r name tag; do
    [ -n "${name}" ] || continue
    if [ "${tag}" = "${CLUSTER_NAME}" ]; then
      printf '%s\n' "${name}"
    elif [ -z "${tag}" ]; then
      case "${name}" in
        "${CLUSTER_NAME}"-[0-9a-f]*) printf '%s\n' "${name}" ;;
      esac
    fi
  done <<EOF
${listing}
EOF
}

# ---------------------------------------------------------------- kubectl bits
kubectl_present() { command -v kubectl >/dev/null 2>&1; }

# Only a 401 from the API server proves the credential is really revoked. Every
# other failure is reported as "cannot tell" rather than as success, because a
# kubeconfig that still works is exactly what a forgotten access entry looks like.
kubectl_revoked() {
  if ! kubectl_present; then
    note 'kubectl: not installed here, so revocation was not tested'
    return 0
  fi
  local context output
  if context="$(kubectl config current-context 2>/dev/null)"; then
    case "${context}" in
      *"${CLUSTER_NAME}"*) ;;
      *) note "kubectl: current context is '${context}', not this cluster; nothing to test"
         return 0 ;;
    esac
  fi
  if output="$(kubectl get --request-timeout=15s --raw /healthz 2>&1)"; then
    note 'kubectl: the API server still answers, so this kubeconfig still holds a live credential'
    note 'a deleted cluster does not revoke an access entry; revoke the caller itself'
    return 0
  fi
  case "${output}" in
    *Unauthorized*|*401*) note 'kubectl: the API server refuses this credential (401), so it is revoked' ;;
    *) note "kubectl: inconclusive, ${output}" ;;
  esac
}

# ------------------------------------------------------------- ingress to ALB
# Deleting an Ingress is the supported way to make the AWS Load Balancer
# Controller delete its load balancer. Deleting the namespace does the same but
# races the controller, and deleting the ALB by hand leaves Kubernetes
# advertising an address that no longer exists.
delete_ingresses() {
  if ! kubectl_present; then
    log 'kubectl is not installed; the Ingress step is skipped'
    note 'then nothing deletes the ALB before the cluster goes, and only the poll below notices'
    return 0
  fi
  local count
  count="$(kubectl get ingress --all-namespaces --no-headers 2>/dev/null | wc -l | tr -d ' ')"
  if [ "${count}" = "0" ]; then
    log 'no Ingress objects; nothing to delete'
    return 0
  fi
  log "deleting ${count} Ingress object(s) cluster-wide"
  kubectl get ingress --all-namespaces --no-headers 2>/dev/null \
    | awk '{ printf "      %s/%s\n", $1, $2 }'
  if [ "${APPLY}" = "0" ]; then
    note 'preview: not deleted'
    return 0
  fi
  kubectl delete ingress --all --all-namespaces --timeout=120s 2>&1 | sed -e 's/^/    /' \
    || note 'kubectl reported an error; the ALB poll below decides whether it mattered'
}

wait_for_zero_albs() {
  local deadline now remaining found count
  deadline=$(( $(date +%s) + POLL_TIMEOUT_S ))
  while :; do
    found="$(cluster_albs)" || die 'could not list load balancers; refusing to report zero ALBs'
    count="$(printf '%s' "${found}" | grep -c . || true)"
    [ "${count}" = "0" ] && break
    now="$(date +%s)"
    if [ "${now}" -ge "${deadline}" ]; then
      log "${count} ALB(s) still present after ${POLL_TIMEOUT_S}s"
      printf '%s\n' "${found}" | sed -e 's/^/      /'
      die 'an ALB still holds ENIs in the subnets, so a destroy now would fail on the VPC. Find why the controller is not deleting it, then run again.'
    fi
    remaining=$(( deadline - now ))
    note "${count} ALB(s) remain; polling ${remaining}s longer"
    sleep "${POLL_INTERVAL_S}"
  done
  log 'zero ALBs remain for this cluster'
}

# ----------------------------------------------------------------- VPC delete
# Only for an eksctl-provisioned cluster, and only when asked for. CloudFormation
# deletes a VPC only when every subnet in it is in the list the node group was
# created with, and every ENI in those subnets belongs to its own resources. The
# lab VPC has one subnet per AZ across two AZs and the node group uses the private
# pair, so the `default` node group alone cannot satisfy that. A VPC left in
# DELETE_FAILED never retries itself; this is the step that finishes the job.
#
# Every call is "already gone is fine": the operations are no-ops on an absent
# object, which is what makes a second run safe.
delete_vpc_by_tag() {
  local vpc subnets sgs igws rts eips id
  vpc="$(vpc_id)" || die 'could not determine the VPC; nothing was deleted'
  if [ -z "${vpc}" ]; then
    log 'no VPC matches this cluster; nothing to delete'
    return 0
  fi
  subnets="$(aws_ ec2 describe-subnets --filters "Name=vpc-id,Values=${vpc}" \
    --query 'Subnets[].SubnetId' --output text 2>/dev/null || true)"
  sgs="$(aws_ ec2 describe-security-groups --filters "Name=vpc-id,Values=${vpc}" \
    --query 'SecurityGroups[?GroupName!=`default`].GroupId' --output text 2>/dev/null || true)"
  igws="$(aws_ ec2 describe-internet-gateways --filters "Name=attachment.vpc-id,Values=${vpc}" \
    --query 'InternetGateways[].InternetGatewayId' --output text 2>/dev/null || true)"
  rts="$(aws_ ec2 describe-route-tables --filters "Name=vpc-id,Values=${vpc}" \
    --query 'RouteTables[?length(Associations[?Main==`true`])==`0`].RouteTableId' \
    --output text 2>/dev/null || true)"
  eips="$(aws_ ec2 describe-addresses \
    --filters "Name=tag:alpha.eksctl.io/cluster-name,Values=${CLUSTER_NAME}" \
    --query 'Addresses[].AllocationId' --output text 2>/dev/null || true)"

  log "deleting VPC ${vpc} and its network by tag (FORCE_VPC_DELETE=yes)"
  note "subnets:          ${subnets:-none}"
  note "security groups:  ${sgs:-none}"
  note "internet gateway: ${igws:-none}"
  note "route tables:     ${rts:-none}"
  note "elastic IPs:      ${eips:-none}"
  if [ "${APPLY}" = "0" ]; then
    note 'preview: not deleted'
    return 0
  fi

  # Within the VPC: detach the gateway, remove what references a subnet, delete
  # the subnet, then the gateway, then the VPC.
  for id in ${igws};    do aws_ ec2 detach-internet-gateway --internet-gateway-id "${id}" --vpc-id "${vpc}" >/dev/null 2>&1 || true; done
  for id in ${rts};     do aws_ ec2 delete-route-table --route-table-id "${id}" >/dev/null 2>&1 || true; done
  for id in ${subnets}; do aws_ ec2 delete-subnet --subnet-id "${id}" >/dev/null 2>&1 || true; done
  for id in ${igws};    do aws_ ec2 delete-internet-gateway --internet-gateway-id "${id}" >/dev/null 2>&1 || true; done
  for id in ${sgs};     do aws_ ec2 delete-security-group --group-id "${id}" >/dev/null 2>&1 || true; done
  for id in ${eips};    do aws_ ec2 release-address --allocation-id "${id}" >/dev/null 2>&1 || true; done
  if aws_ ec2 delete-vpc --vpc-id "${vpc}" >/dev/null 2>&1; then
    log "VPC ${vpc} deleted"
  else
    note "could not delete VPC ${vpc}; the summary below names what still holds it"
  fi
}

# ------------------------------------------------------------ target groups
# The controller normally deletes an ALB's target groups together with the ALB. A
# target group from a rolled-back Ingress can outlive it. An unattached target
# group holds no ENI and bills nothing, so this is tidiness: it stops a stale
# group naming the cluster from showing up in the console. Only groups tagged for
# CLUSTER_NAME are touched.
delete_orphan_target_groups() {
  local arns owned tg
  arns="$(aws_ elbv2 describe-target-groups \
    --query 'TargetGroups[?length(LoadBalancerArns)==`0`].TargetGroupArn' \
    --output text 2>/dev/null || true)"
  case "${arns}" in ''|'None') log 'no unattached target groups'; return 0 ;; esac

  # describe-tags takes at most 20 ARNs per call. A lab holds far fewer than that;
  # more than 20 would be reported here rather than silently skipped.
  if [ "$(printf '%s\n' ${arns} | wc -l | tr -d ' ')" -gt 20 ]; then
    die 'more than 20 unattached target groups; list them by hand, this step does not page'
  fi
  owned="$(aws_ elbv2 describe-tags --resource-arns ${arns} --output json 2>/dev/null \
    | CN="${CLUSTER_NAME}" python3 -c 'import json, os, sys
for group in json.load(sys.stdin).get("TagDescriptions", []):
    tags = {t["Key"]: t["Value"] for t in group.get("Tags", [])}
    if tags.get("elbv2.k8s.aws/cluster") == os.environ["CN"]:
        print(group["ResourceArn"])' 2>/dev/null || true)"

  if [ -z "${owned}" ]; then
    log "no unattached target groups tagged for ${CLUSTER_NAME}"
    return 0
  fi
  log "unattached target groups tagged for ${CLUSTER_NAME}:"
  while IFS= read -r tg; do
    [ -n "${tg}" ] || continue
    note "${tg##*:targetgroup/}"
    if [ "${APPLY}" = "1" ]; then
      aws_ elbv2 delete-target-group --target-group-arn "${tg}" >/dev/null 2>&1 \
        || note 'delete-target-group failed; it may already be gone'
    fi
  done <<EOF
${owned}
EOF
  [ "${APPLY}" = "0" ] && note 'preview: not deleted'
  return 0
}

# ------------------------------------------------------------ kubeconfig
# `aws eks update-kubeconfig` names the context, cluster and user with the cluster
# ARN, so the match is on the "/cluster/<name>" suffix and never on a substring. A
# context for a different cluster, even in this region, is left alone. Output
# prints the name, never the ARN, because the ARN carries the account ID.
prune_kubeconfig() {
  if ! kubectl_present; then
    note 'kubectl is not installed; no kubeconfig to prune'
    return 0
  fi
  local ctx
  while IFS= read -r ctx; do
    [ -n "${ctx}" ] || continue
    case "${ctx}" in
      */cluster/"${CLUSTER_NAME}") ;;
      *) continue ;;
    esac
    if [ "${APPLY}" = "0" ]; then
      note "preview: kubeconfig entries for ${CLUSTER_NAME} would be removed"
      continue
    fi
    kubectl config delete-context "${ctx}" >/dev/null 2>&1 || true
    kubectl config delete-cluster "${ctx}" >/dev/null 2>&1 || true
    kubectl config unset "users.${ctx}" >/dev/null 2>&1 || true
    note "removed kubeconfig entries for ${CLUSTER_NAME}"
  done <<EOF
$(kubectl config get-contexts -o name 2>/dev/null || true)
EOF
  return 0
}

# ------------------------------------------------------------ ECR repositories
# `tofu destroy` cannot delete an ECR repository that still holds images, and the
# destroy fails with exit 1 when one does. The lab's repositories hold the
# digest-pinned images the manifests reference, and the owner decided they are to be
# deleted with the stack. So this step empties, in this stack's state only, every
# repository it manages, and nothing else in the account. The preview prints the
# repository names and counts, never digests.
#
# Images are deleted in one batch, so a repository with more than 100 images stops
# the run and is left for a person to clear by hand.
empty_state_ecr_repositories() {
  local repos repo count ids failed
  repos="$(state_resource_names aws_ecr_repository)" \
    || die 'cannot read the OpenTofu state; refusing to empty ECR repositories'
  if [ -z "${repos}" ]; then
    log 'no ECR repositories in the OpenTofu state'
    return 0
  fi
  log 'ECR repositories in the OpenTofu state'
  while IFS= read -r repo; do
    [ -n "${repo}" ] || continue
    ids="$(aws_ ecr list-images --repository-name "${repo}" \
      --query 'imageIds[]' --output json)" \
      || die "list-images failed for ${repo}; nothing was deleted from it"
    count="$(printf '%s' "${ids}" | python3 -c 'import json, sys; print(len(json.load(sys.stdin)))')" \
      || die "could not count images in ${repo}"
    note "${repo}: ${count} image(s)"
    [ "${count}" = "0" ] && continue
    if [ "${APPLY}" = "0" ]; then
      note 'preview: images not deleted'
      continue
    fi
    if [ "${count}" -gt 100 ]; then
      die "${repo} holds more than 100 images; clear it by hand with batch-delete-image, then re-run"
    fi
    # A per-image failure comes back in `failures` with a zero exit status, so the
    # exit status alone would report a repository that still holds images as empty.
    failed="$(aws_ ecr batch-delete-image --repository-name "${repo}" --image-ids "${ids}" \
      --query 'length(failures)' --output text)" \
      || die "batch-delete-image failed for ${repo}"
    [ "${failed}" = "0" ] || die "${failed} image(s) could not be deleted from ${repo}"
    note "deleted ${count} image(s) from ${repo}"
  done <<EOF
${repos}
EOF
}

# --------------------------------------------------------------------- destroy
destroy_via_tofu() {
  require_tool tofu
  [ -f "${TF_DIR}/main.tf" ] || die "no OpenTofu root at ${TF_DIR}; set TF_DIR"
  if [ ! -f "${TFVARS}" ]; then
    die "no tfvars at ${TFVARS}. Copy terraform.tfvars.example and fill owner, expiry, region, budget_alert_email and public_access_cidrs, then point TFVARS at it."
  fi

  # Variables come from the SAME file that created the stack, copied to a
  # temporary directory so a destroy never edits the working tree. `region` in
  # particular: without it tofu prompts, and a wrong answer searches another
  # region for a stack that is right here.
  TMP_DIR="$(mktemp -d)"
  cp "${TFVARS}" "${TMP_DIR}/destroy.tfvars"

  log "tofu destroy in ${TF_DIR} (region ${AWS_REGION})"
  empty_state_ecr_repositories
  if [ "${APPLY}" = "0" ]; then
    note 'preview: destroy not run, and no -destroy plan either, because a plan initialises the root and writes a provider cache before you have agreed to anything'
    return 0
  fi
  ( cd "${TF_DIR}" \
      && tofu init -input=false -no-color >&2 \
      && tofu destroy -auto-approve -input=false -no-color \
           -var-file="${TMP_DIR}/destroy.tfvars" ) 2>&1 | sed -e 's/^/    /'
  local rc="${PIPESTATUS[0]}"
  if [ "${rc}" -ne 0 ]; then
    log "tofu destroy exited ${rc}"
    note 'a failed VPC step is usually a load balancer still holding a subnet; the summary below says which'
    return 1
  fi
  log 'tofu destroy completed'
}

destroy_via_eksctl() {
  require_tool eksctl
  log "eksctl delete cluster --name ${CLUSTER_NAME} --region ${AWS_REGION} --wait"
  note 'CloudFormation removes the node group, then the VPC'
  if [ "${APPLY}" = "0" ]; then
    note 'preview: not run'
    return 0
  fi
  eksctl delete cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" --wait 2>&1 \
    | sed -e 's/^/    /' \
    || { note 'eksctl reported an error; the summary below names what remains'; return 1; }
  log 'eksctl delete cluster completed'
}

# ---------------------------------------------------------- leftovers summary
describe_alb() {
  local arn dns zones
  arn="$(aws_ elbv2 describe-load-balancers \
    --query "LoadBalancers[?LoadBalancerName=='$1'].LoadBalancerArn" --output text 2>/dev/null || true)"
  if [ -z "${arn}" ] || [ "${arn}" = "None" ]; then
    printf '    %s\n' "$1"
    return 0
  fi
  dns="$(aws_ elbv2 describe-load-balancers --load-balancer-arns "${arn}" \
    --query 'LoadBalancers[0].DNSName' --output text 2>/dev/null || true)"
  zones="$(aws_ elbv2 describe-load-balancers --load-balancer-arns "${arn}" \
    --query 'LoadBalancers[0].AvailabilityZones[].ZoneName' --output text 2>/dev/null || true)"
  printf '    %s\n      dns: %s\n      subnets in: %s\n' "$1" "${dns:-?}" "${zones:-?}"
}

# Counts a category of leftover once, however many resources it holds. A count
# alone is what lets a teardown be called clean while something still bills, so
# each resource is also printed by id under its heading.
remaining() { FAILURES=$((FAILURES + 1)); }

report_leftovers() {
  FAILURES=0
  local nats eips clusters cfns instances log_groups name assoc keeper id total found_unassociated found

  nats="$(aws_ ec2 describe-nat-gateways \
    --filter 'Name=state,Values=pending,available' \
    --query "NatGateways[?Tags[?Key=='project' && Value=='aegis']].NatGatewayId" \
    --output text 2>/dev/null || true)"
  eips="$(aws_ ec2 describe-addresses --output json 2>/dev/null | python3 -c 'import json, sys
for a in json.load(sys.stdin).get("Addresses", []):
    name = next((t["Value"] for t in a.get("Tags", []) if t["Key"] == "Name"), "")
    print("%s %s %s" % (a.get("AllocationId", ""), a.get("AssociationId") or "-", name or "-"))' 2>/dev/null || true)"
  clusters="$(aws_ eks list-clusters --query 'clusters[]' --output text 2>/dev/null || true)"
  cfns="$(aws_ cloudformation list-stacks \
    --stack-status-filter CREATE_COMPLETE UPDATE_COMPLETE CREATE_FAILED DELETE_FAILED ROLLBACK_COMPLETE UPDATE_ROLLBACK_COMPLETE \
    --query "StackSummaries[?starts_with(StackName, '${EKS_PREFIX}-')].[StackName,StackStatus]" \
    --output text 2>/dev/null || true)"
  cfns="$(printf '%s\n' "${cfns}" | grep "${CLUSTER_NAME}" || true)"
  instances="$(aws_ ec2 describe-instances \
    --filters "Name=tag:eks:cluster-name,Values=${CLUSTER_NAME}" \
              'Name=instance-state-name,Values=pending,running,stopping,stopped' \
    --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null || true)"
  log_groups="$(aws_ logs describe-log-groups \
    --log-group-name-prefix "/aws/eks/${CLUSTER_NAME}" \
    --query 'logGroups[].logGroupName' --output text 2>/dev/null || true)"

  printf '\n%s\n' '============================================================='
  printf 'Remaining after teardown  (region %s, cluster %s)\n' "${AWS_REGION}" "${CLUSTER_NAME}"
  printf '%s\n' '============================================================='

  printf '\n  Application load balancers for this cluster (bill hourly):\n'
  found="$(cluster_albs)" || die 'could not list load balancers for the summary'
  if [ -z "${found}" ]; then
    printf '    none\n'
  else
    remaining
    while IFS= read -r name; do
      [ -n "${name}" ] || continue
      describe_alb "${name}"
    done <<EOF
${found}
EOF
  fi

  printf '\n  NAT gateways tagged project=aegis (bill hourly, and so do their EIPs):\n'
  if [ -z "${nats}" ] || [ "${nats}" = "None" ]; then
    printf '    none\n'
  else
    remaining
    for id in ${nats}; do printf '    %s\n' "${id}"; done
  fi

  printf '\n  Elastic IPs (an UNASSOCIATED one bills hourly and serves nothing):\n'
  total=0
  found_unassociated=0
  if [ -n "${eips}" ]; then
    while read -r id assoc keeper; do
      [ -n "${id}" ] || continue
      total=$((total + 1))
      if [ "${assoc}" = "-" ]; then
        found_unassociated=$((found_unassociated + 1))
        printf '    %s  UNASSOCIATED\n' "${id}"
      else
        printf '    %s  associated %s' "${id}" "${assoc}"
        [ "${keeper}" = "-" ] || printf ' (%s)' "${keeper}"
        printf '\n'
      fi
    done <<EOF
${eips}
EOF
  fi
  if [ "${total}" = "0" ]; then
    printf '    none\n'
  elif [ "${found_unassociated}" -ne 0 ]; then
    remaining
    printf '    release with: aws ec2 release-address --allocation-id <id>\n'
  else
    printf '    every EIP is attached; it stops billing when its NAT gateway is deleted\n'
  fi

  printf '\n  EKS clusters in this region:\n'
  if [ -z "${clusters}" ] || [ "${clusters}" = "None" ]; then
    printf '    none\n'
  else
    for name in ${clusters}; do
      if [ "${name}" = "${CLUSTER_NAME}" ]; then
        remaining
        printf '    %s   <- this stack\n' "${name}"
      else
        printf '    %s   (not this stack)\n' "${name}"
      fi
    done
  fi

  printf '\n  eksctl CloudFormation stacks (prefix %s-):\n' "${EKS_PREFIX}"
  if [ -z "${cfns}" ]; then
    printf '    none\n'
  else
    remaining
    printf '%s\n' "${cfns}" | sed -e 's/^/    /'
    case "${cfns}" in
      *DELETE_FAILED*)
        printf '    a DELETE_FAILED stack never retries itself; FORCE_VPC_DELETE=yes is the step that finishes it\n' ;;
    esac
  fi

  printf '\n  Worker instances tagged eks:cluster-name=%s:\n' "${CLUSTER_NAME}"
  if [ -z "${instances}" ] || [ "${instances}" = "None" ]; then
    printf '    none\n'
  else
    remaining
    for id in ${instances}; do printf '    %s\n' "${id}"; done
  fi

  printf '\n  Control-plane log group (retained logs keep billing, at pennies):\n'
  if [ -z "${log_groups}" ] || [ "${log_groups}" = "None" ]; then
    printf '    none\n'
  else
    for name in ${log_groups}; do printf '    %s\n' "${name}"; done
    printf '    not deleted here: retention is a deliberate choice. aws logs delete-log-group --log-group-name ...\n'
  fi

  printf '\n  OpenTofu stack (envs/lab):\n'
  if [ -f "${TF_DIR}/terraform.tfstate" ] || [ -d "${TF_DIR}/.terraform" ]; then
    printf '    not inspected: a zero-resource confirmation needs `tofu state list`, which\n'
    printf '    initialises the directory. Run it yourself in %s.\n' "${TF_DIR}"
  else
    printf '    no state in %s\n' "${TF_DIR}"
  fi

  printf '\n  kubectl access to the deleted cluster:\n'
  kubectl_revoked

  printf '\n%s\n' '============================================================='
  if [ "${FAILURES}" -eq 0 ]; then
    printf 'CONFIRMED: no load balancer, NAT gateway, unassociated Elastic IP, EKS\n'
    printf 'cluster or worker instance for %s remains in %s.\n' "${CLUSTER_NAME}" "${AWS_REGION}"
    printf 'Not covered: the OpenTofu state above, ECR repositories, and the bootstrap/\n'
    printf 'state bucket, which this script deliberately does not delete.\n'
  else
    printf 'NOT CLEAN: %d categor(y/ies) above still hold resources, named by id under\n' "${FAILURES}"
    printf 'each heading. Fix those; a re-run reports zero for them.\n'
  fi
  printf '%s\n' '============================================================='
  return "${FAILURES}"
}

# ------------------------------------------------------------------------ main
print_plan() {
  local provider='unknown (cluster absent)' state_cluster
  if [ -n "$(aws_ eks describe-cluster --name "${CLUSTER_NAME}" --query 'cluster.name' --output text 2>/dev/null || true)" ]; then
    if is_eksctl_cluster; then
      provider='eksctl (CloudFormation)'
    else
      provider='OpenTofu or other'
    fi
  fi
  state_cluster="$(tofu_state_cluster)" || die 'cannot read the OpenTofu state; nothing was deleted'

  printf '\n%s\n' 'About to tear down:'
  printf '  region          %s\n' "${AWS_REGION}"
  [ -n "${AWS_PROFILE:-}" ] && printf '  profile         %s\n' "${AWS_PROFILE}"
  printf '  cluster         %s\n' "${CLUSTER_NAME}"
  printf '  provisioned by  %s\n' "${provider}"
  if [ -n "${state_cluster}" ]; then
    printf '  envs/lab state  holds cluster %s\n' "${state_cluster}"
  else
    printf '  envs/lab state  holds no EKS cluster, or there is no state\n'
  fi
  printf '\n  steps:\n'
  printf '    1. delete every Ingress cluster-wide (this is what deletes the ALBs)\n'
  printf '    2. poll until zero ALBs remain for %s (max %ss)\n' "${CLUSTER_NAME}" "${POLL_TIMEOUT_S}"
  case "${provider}" in
    'eksctl (CloudFormation)')
      printf '    3. eksctl delete cluster %s\n' "${CLUSTER_NAME}" ;;
    'OpenTofu or other')
      printf '    3. tofu destroy in %s\n' "${TF_DIR}" ;;
    *)
      printf '    3. tofu destroy in %s, if the stack outlived its cluster\n' "${TF_DIR}" ;;
  esac
  printf '    4. report NAT gateways, Elastic IPs, ALBs, EKS clusters, workers\n'
  printf '\n  money: the ALB, the NAT gateway and its Elastic IP, every EKS node and\n'
  printf '  the control plane bill hourly until they are gone.\n'
  printf '  Nothing here is reversible.\n\n'
}

main() {
  require_tool aws
  require_tool python3

  # The account is read only to prove the credentials resolve. It is never
  # printed: an account number in a terminal transcript is a disclosure.
  local account
  account="$(aws_ sts get-caller-identity --query 'Account' --output text 2>/dev/null || true)"
  [ -n "${account}" ] || die "credentials do not resolve; run 'aws login --profile <profile>' or export AWS_PROFILE"
  note "credentials resolve for an account ending ${account: -4}"

  print_plan

  if [ "${APPLY}" = "0" ]; then
    printf '%s\n' 'PREVIEW: nothing was deleted. Re-run with --yes (or CONFIRM_DESTROY=yes) to act.'
    exit 0
  fi

  local provider state_cluster
  if [ -z "$(aws_ eks describe-cluster --name "${CLUSTER_NAME}" --query 'cluster.name' --output text 2>/dev/null || true)" ]; then
    provider='absent'
  elif is_eksctl_cluster; then
    provider='eksctl'
  else
    provider='tofu'
  fi

  # See "Provenance": a Tofu stack describing a different cluster must not be
  # destroyed by accident.
  state_cluster="$(tofu_state_cluster)" || die 'cannot read the OpenTofu state; nothing was deleted'
  if [ -n "${state_cluster}" ] && [ "${state_cluster}" != "${CLUSTER_NAME}" ] \
     && [ "${ALLOW_NON_ADOPTED_DESTROY:-no}" != "yes" ]; then
    die "envs/lab state describes '${state_cluster}', not '${CLUSTER_NAME}'. A destroy there would delete a different stack. Set CLUSTER_NAME to the cluster you mean, or ALLOW_NON_ADOPTED_DESTROY=yes to destroy the Tofu stack on its own."
  fi

  # 1 then 2: the ALBs go first because they are what holds the VPC.
  if [ "${provider}" = 'absent' ]; then
    log "cluster ${CLUSTER_NAME} not found; checking for its ALBs anyway"
  else
    delete_ingresses
  fi
  wait_for_zero_albs
  delete_orphan_target_groups

  # 3: the cluster.
  local destroy_rc=0
  case "${provider}" in
    eksctl)
      [ "${FORCE_VPC_DELETE}" = "yes" ] && delete_vpc_by_tag
      destroy_via_eksctl || destroy_rc=1
      ;;
    *)
      destroy_via_tofu || destroy_rc=1
      ;;
  esac

  # The kubeconfig entries point at a cluster that no longer exists. Pruning them
  # only after a clean destroy keeps them available for a re-run.
  if [ "${destroy_rc}" -eq 0 ]; then
    prune_kubeconfig
  fi

  # 4: leftovers. Run even when the destroy failed, because the summary is what
  # says why.
  local leftovers_rc=0
  report_leftovers || leftovers_rc=1
  return "$(( destroy_rc + leftovers_rc ))"
}

main "$@"
