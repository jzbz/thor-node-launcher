#!/usr/bin/env python3
"""Monitor security-sensitive GitHub repos for new commits, branches, and PRs."""

from common import (
    DISCORD_WEBHOOK_THORSEC,
    discord,
    http_get,
    log,
    read_state,
    write_state,
)

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

REPOS = ["bnb-chain/tss-lib"]

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------


def check_commits(repo, repo_state):
    """Check for new commits on default branch. Returns updated state or raises."""
    log.info(f"checking {repo} for commits...")
    res = http_get(f"https://api.github.com/repos/{repo}/branches/master")
    commit = res["commit"]["sha"]
    prev_commit = repo_state.get("commit")
    if prev_commit and prev_commit != commit:
        discord(
            "\n".join([
                "### New Commit Detected",
                f"> **Repo:** https://github.com/{repo}",
                f"> **Message:** `{res['commit']['commit']['message'].splitlines()[0]}`",
            ]),
            DISCORD_WEBHOOK_THORSEC,
        )
    repo_state["commit"] = commit


def check_branches(repo, repo_state):
    """Check for new branches. Returns updated state or raises."""
    log.info(f"checking {repo} for new branches...")
    res = http_get(f"https://api.github.com/repos/{repo}/branches")
    branches = {x["name"] for x in res}
    prev_branches = set(repo_state.get("branches", []))
    if prev_branches:
        new_branches = branches - prev_branches
        if new_branches:
            lines = [
                "### New Branch Detected",
                f"> **Repo:** https://github.com/{repo}",
            ]
            for branch in new_branches:
                lines.append(f"> **Branch:** `{branch}`")
            discord("\n".join(lines), DISCORD_WEBHOOK_THORSEC)
    repo_state["branches"] = sorted(branches)


def check_prs(repo, repo_state):
    """Check for new PRs. Returns updated state or raises."""
    log.info(f"checking {repo} for new PRs...")
    res = http_get(f"https://api.github.com/repos/{repo}/pulls")
    prs = {x["number"]: x for x in res}
    prev_prs = set(repo_state.get("prs", []))
    if prev_prs:
        new_prs = set(prs.keys()) - prev_prs
        if new_prs:
            lines = [
                "### New PR Detected",
                f"> **Repo:** https://github.com/{repo}",
            ]
            for pr_num in new_prs:
                pr = prs[pr_num]
                lines.append(
                    f"> **PR:** [{pr['title']}]({pr['html_url']})"
                )
            discord("\n".join(lines), DISCORD_WEBHOOK_THORSEC)
    repo_state["prs"] = sorted(prs.keys())


def main():
    state = read_state("security-updates", {})

    for repo in REPOS:
        repo_state = state.setdefault(repo, {})

        # each check fetches, alerts, then updates state atomically -
        # if discord fails, state is not updated so we retry next run
        for check in [check_commits, check_branches, check_prs]:
            try:
                check(repo, repo_state)
            except Exception as e:
                log.error(f"{check.__name__} failed for {repo}: {e}")
                raise

    write_state("security-updates", state)
    log.info("done")


if __name__ == "__main__":
    main()
