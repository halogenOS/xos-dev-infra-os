{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.forgejo;

  # A bitmap index lets a clone send the existing pack as it is, without
  # walking every object of the repository first. The geometric repack keeps
  # the largest pack as it is and only rolls the smaller packs up into it.
  repositoryMaintenance = pkgs.writeShellApplication {
    name = "forgejo-repository-maintenance";
    runtimeInputs = [
      pkgs.git
      pkgs.findutils
    ];
    text = ''
      root=${lib.escapeShellArg cfg.repositoryRoot}
      if [ ! -d "$root" ]; then
        echo "repository root $root does not exist" >&2
        exit 1
      fi

      # --git-dir: on a directory that is not a repository, git -C searches
      # the parent directories for one and maintains that one.
      maintain_repository() {
        # A run killed by the memory limit leaves temporary packs and lock
        # files behind, and git refuses to work on a locked repository.
        # Maintenance operations hold these files for minutes at most.
        for dir in "$1/objects/pack" "$1/objects/info/commit-graphs"; do
          if [ -d "$dir" ]; then
            find "$dir" -maxdepth 1 \( -name 'tmp_*' -o -name '.tmp-*' -o -name '*.lock' \) -mmin +60 -delete
          fi
        done
        git --git-dir="$1" repack --geometric=2 -d --write-midx --write-bitmap-index \
          && git --git-dir="$1" commit-graph write --reachable --split
      }

      # dotglob: <user>/.profile.git is a repository too.
      shopt -s nullglob dotglob
      repositories=("$root"/*/*.git)
      failed=()
      for repository in "''${repositories[@]}"; do
        if maintain_repository "$repository"; then
          continue
        fi
        if [ ! -d "$repository" ]; then
          echo "skipped $repository: deleted while maintenance ran"
          continue
        fi
        echo "maintenance of $repository failed" >&2
        failed+=("$repository")
      done

      echo "maintained $((''${#repositories[@]} - ''${#failed[@]})) of ''${#repositories[@]} repositories"
      if [ "''${#failed[@]}" -gt 0 ]; then
        echo "maintenance failed for: ''${failed[*]}" >&2
        exit 1
      fi
    '';
  };
in
{
  systemd.services.forgejo-repository-maintenance = {
    description = "Bitmap index and commit graph for every Forgejo repository";
    startAt = "*-*-* 03:00:00";
    # If the backup is still running when the timer fires, this job waits
    # until the backup has finished.
    after = [ "btrbk-backup.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe repositoryMaintenance;
      User = cfg.user;
      Group = cfg.group;
      Nice = 19;
      CPUWeight = "idle";
      CPUQuota = "100%";
      IOSchedulingClass = "idle";
      # Leaves a quarter of the memory to Forgejo and PostgreSQL. A
      # repository that needs more fails on its own, and the loop goes on
      # with the next one.
      MemoryMax = "75%";
      OOMPolicy = "continue";
      ProtectSystem = "strict";
      ReadWritePaths = [ cfg.repositoryRoot ];
    };
  };
}
