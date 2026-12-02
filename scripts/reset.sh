#!/usr/bin/env bash
# Reset the demo between rehearsals / deliveries.
#
#   scripts/reset.sh            # remove waves + adopted VMs from Git, clean MTV objects
#   scripts/reset.sh --vms      # ALSO delete migrated VMs in vm-wave-* namespaces
#
# Note: a vSphere VM can only be migrated once per lab environment (MAC
# addresses would collide). Deleting migrated VMs lets you re-run a wave.
# Adopted VMs (e.g. vmimported/database) are never deleted - only released
# from Git. Their CPU is NOT reverted automatically; use resize-vm-pr.sh first
# if you want to restore it.
source "$(dirname "$0")/lib.sh"
DELETE_VMS=false; [[ "${1:-}" == "--vms" ]] && DELETE_VMS=true
require_oc_login
require_clean_main
cd "$REPO_ROOT"

echo "This will:"
echo "  - push a commit to $REPO_BRANCH removing migration-waves/* and vms/*"
echo "  - delete MTV Migrations, then let Argo CD prune Plans/Maps in $MTV_NAMESPACE"
echo "  - delete stale migration/*, adopt/*, resize/* PR branches"
$DELETE_VMS && echo "  - DELETE namespaces vm-wave-* and every VM in them"
read -r -p "Continue? [y/N] " a; [[ "$a" == [yY] ]] || exit 1

# 1. Stop any running migration first (Migrations are never in Git).
oc delete migration.forklift.konveyor.io -n "$MTV_NAMESPACE" -l migration-wave --ignore-not-found

# 2. Remove waves + adopted VMs from Git.
shopt -s nullglob
for d in migration-waves/*/ vms/*/; do git rm -rq -- "$d"; done
shopt -u nullglob
if ! git diff --cached --quiet; then
  git commit -q -m "demo: reset migration waves and adopted VMs"
  git push -q origin "$REPO_BRANCH"
  ok "Git reset pushed"
fi
SHA=$(git rev-parse HEAD)

# 3. Let Argo CD prune Plans/Maps itself. Deleting them directly before Argo
#    has seen the commit just makes selfHeal recreate them from the old one.
info "Waiting for Argo CD to sync $(git rev-parse --short HEAD) and prune the waves"
oc -n "$GITOPS_NAMESPACE" annotate applications.argoproj.io migration-waves vm-lifecycle \
  argocd.argoproj.io/refresh=hard --overwrite >/dev/null
app_at_head() {
  [[ "$(oc -n "$GITOPS_NAMESPACE" get applications.argoproj.io migration-waves \
        -o jsonpath='{.status.sync.revision} {.status.operationState.phase}')" == "$SHA Succeeded" ]] \
  && [[ -z "$(oc get plan.forklift.konveyor.io -n "$MTV_NAMESPACE" -l migration-wave -o name)" ]]
}
if ! (wait_for "Argo CD pruned the migration waves" 240 app_at_head); then
  # Safety net: delete leftovers in the background and clear any Plan stuck on
  # a foregroundDeletion finalizer (MTV's webhook blocks the GC from removing it).
  warn "Argo CD did not finish pruning - cleaning up directly"
  oc delete plan.forklift.konveyor.io,networkmap.forklift.konveyor.io,storagemap.forklift.konveyor.io \
    -n "$MTV_NAMESPACE" -l migration-wave --ignore-not-found --wait=false
  for p in $(oc get plan.forklift.konveyor.io -n "$MTV_NAMESPACE" -l migration-wave -o name); do
    oc patch "$p" -n "$MTV_NAMESPACE" --type=json -p '[{"op":"remove","path":"/metadata/finalizers"}]' || true
  done
fi

# 4. Delete stale PR branches so the open-*/adopt/resize scripts can reuse names.
for b in $(git ls-remote --heads origin 'migration/*' 'adopt/*' 'resize/*' | awk '{sub("refs/heads/","",$2); print $2}'); do
  git push -q origin --delete "$b" && ok "deleted remote branch $b"
done
for b in $(git for-each-ref --format='%(refname:short)' refs/heads/migration refs/heads/adopt refs/heads/resize); do
  git branch -qD "$b"
done

# Release adopted VMs from Argo tracking (they stay running).
for vm in $(oc get vm -A -l app.kubernetes.io/managed-by=argocd -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{" "}{end}'); do
  oc label vm -n "${vm%/*}" "${vm#*/}" app.kubernetes.io/managed-by- app.kubernetes.io/instance- >/dev/null
  oc annotate vm -n "${vm%/*}" "${vm#*/}" argocd.argoproj.io/sync-options- argocd.argoproj.io/tracking-id- gitops/adopted-from- >/dev/null
  ok "released $vm from GitOps"
done

# 5. Wave namespaces are never pruned by Argo (Prune=false) - delete on request.
if $DELETE_VMS; then
  for ns in $(oc get ns -l migration-wave -o name); do
    oc delete "$ns" --timeout=300s
  done
fi
ok "reset complete"
