# Sourced by tests, not a test. The container's loop tells an agent about its surroundings
# from what is mounted: the tests say what is, whatever the machine they run on has in
# /upstream and /outer (an agent's container has both, the lab's server has neither).
mkdir -p "$T/shared-repo"
export UPSTREAM="$T/shared-repo" OUTER="$T/shared-repo" WORK="$T/no-clone/repo"

# old_origins <project dir>: gives a project made by "lab chat" the two shared repositories,
# as every project had them before a chat agent alone went without (and as a project has
# them once a worker team arrived).
old_origins() {
  local p="$1" g
  for g in upstream workspace; do
    git init -q --bare "$p/$g.git"
    git --git-dir "$p/$g.git" config receive.denyNonFastForwards true
    git --git-dir "$p/$g.git" config receive.denyDeletes true
    git --git-dir "$p/$g.git" config receive.autoGc false
    echo 'ref: refs/heads/lab-unused' > "$p/$g.git/HEAD"
  done
  git -C "$p/work/repo" push -q "$p/upstream.git" main:refs/heads/main
  git -C "$p/work" push -q "$p/workspace.git" main:refs/heads/main
}
