{ config, pkgs, ... }:

let
  # Nix-patched Bun bypasses nix-ld when dlopen loads npm native addons.
  # Scope the compatibility libraries to Bun and its child processes; setting
  # LD_LIBRARY_PATH for the desktop session can break Hyprland's runtime.
  bunWithNativeLibraries = pkgs.symlinkJoin {
    name = "bun-native-libraries-${pkgs.bun.version}";
    paths = [ pkgs.bun ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      rm $out/bin/bun $out/bin/bunx
      makeWrapper ${pkgs.bun}/bin/bun $out/bin/bun \
        --suffix LD_LIBRARY_PATH : ${pkgs.lib.makeLibraryPath config.programs.nix-ld.libraries}
      makeWrapper ${pkgs.bun}/bin/bun $out/bin/bunx \
        --argv0 bunx \
        --suffix LD_LIBRARY_PATH : ${pkgs.lib.makeLibraryPath config.programs.nix-ld.libraries}
    '';
  };
  heliumVersion = "0.21.3.1";
  heliumBrowserApp = pkgs.appimageTools.wrapType2 rec {
    pname = "helium";
    version = heliumVersion;
    src = pkgs.fetchurl {
      url = "https://github.com/imputnet/helium-linux/releases/download/${version}/helium-${version}-x86_64.AppImage";
      hash = "sha256-qFQFlsk6RGMWBWAvO8Tu2lv/g+saOosC5NBKTIRz4p0=";
    };
    extraInstallCommands =
      let
        desktopItem = pkgs.makeDesktopItem {
          name = "helium";
          desktopName = "Helium";
          genericName = "Web Browser";
          exec = "helium %U";
          categories = [ "Network" "WebBrowser" ];
          mimeTypes = [
            "text/html"
            "text/xml"
            "x-scheme-handler/http"
            "x-scheme-handler/https"
          ];
        };
      in
      ''
        mkdir -p $out/share/applications
        cp ${desktopItem}/share/applications/helium.desktop $out/share/applications/
      '';
  };
  heliumBrowser = pkgs.symlinkJoin {
    name = "helium-${heliumVersion}";
    paths = [ heliumBrowserApp ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      rm -f $out/bin/helium
      makeWrapper ${heliumBrowserApp}/bin/helium $out/bin/helium \
        --run 'ulimit -c 0' \
        --set GTK_USE_PORTAL 1 \
        --set XDG_CURRENT_DESKTOP Hyprland \
        --set XDG_SESSION_DESKTOP Hyprland \
        --set XDG_SESSION_TYPE wayland \
        --set NIXOS_OZONE_WL 1 \
        --add-flags --ozone-platform=wayland \
        --add-flags --enable-features=UsePortalFileDialog \
        --add-flags --disable-features=VaapiVideoDecoder,VaapiVideoEncoder,VaapiVideoDecodeLinuxGL
    '';
  };
  meetSafe = pkgs.writeShellScriptBin "meet-safe" ''
    # Keep a browser failure from invoking systemd-coredump on a multi-GB process.
    ulimit -c 0
    export GTK_USE_PORTAL=1
    export MOZ_ENABLE_WAYLAND=1
    export XDG_CURRENT_DESKTOP=Hyprland
    export XDG_SESSION_DESKTOP=Hyprland
    export XDG_SESSION_TYPE=wayland
    exec ${pkgs.firefox}/bin/firefox --new-window https://meet.google.com "$@"
  '';
  meetSafeDesktop = pkgs.makeDesktopItem {
    name = "meet-safe";
    desktopName = "Google Meet (Firefox)";
    genericName = "Video Meeting";
    exec = "meet-safe";
    icon = "firefox";
    categories = [ "Network" "VideoConference" ];
  };
in
{
  imports = [
    ./hardware-configuration.nix
  ];

  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  # A bare `nixos-rebuild` uses /etc/nixos/flake.nix, which still held the
  # install-time copy from May 2026. Point it at this repo instead; the
  # string (not a path) keeps it a live link rather than a store snapshot.
  environment.etc."nixos/flake.nix".source = "/home/adrian/dotfiles/nixos/flake.nix";
  # Nix downloads/unpacks through a root daemon outside the user session.
  # Keep updates from saturating the shared root disk while the desktop is in use.
  nix.settings.max-substitution-jobs = 2;
  nix.settings.max-jobs = 1;
  nix.settings.cores = 2;
  # Yield to the desktop by priority, not by hard caps. The former 16 MB/s
  # write / 64 MB/s read io.max on nix-daemon made one system build run for
  # over an hour on 2026-11-15 while IO pressure sat at ~80%: its throttled
  # writeback held up the shared ext4 journal (jbd2) that every other
  # process's writes and fsyncs wait on. The idle I/O class is honoured by
  # BFQ (selected below), which still serves it when the disk is otherwise idle.
  nix.daemonCPUSchedPolicy = "idle";
  nix.daemonIOSchedClass = "idle";
  systemd.services.nix-daemon.serviceConfig.CPUWeight = 10;
  # Nothing removed old generations or unreferenced store paths: by
  # 2026-12-11 the root disk was 98 % full with 12 system generations kept.
  # A full QLC drive loses its SLC write cache, so free space is performance.
  nix.gc = {
    automatic = true;
    dates = "weekly";
    persistent = true;
    options = "--delete-older-than 7d";
  };
  systemd.services.nix-gc.serviceConfig = {
    CPUSchedulingPolicy = "idle";
    IOSchedulingClass = "idle";
  };
  nix.optimise = {
    automatic = true;
    dates = [ "weekly" ];
  };
  systemd.services.nix-optimise.serviceConfig = {
    CPUSchedulingPolicy = "idle";
    IOSchedulingClass = "idle";
  };
  # Automatically run GC during Nix builds if free space dips below 40 GiB,
  # reclaiming up to 75 GiB so the QLC SSD keeps SLC cache headroom.
  nix.settings.min-free = 40 * 1024 * 1024 * 1024;
  nix.settings.max-free = 75 * 1024 * 1024 * 1024;
  nixpkgs.config.allowUnfree = true;

  programs.nix-ld = {
    enable = true;
    libraries = with pkgs; [
      stdenv.cc.cc
      zlib
      zstd
      openssl
      libffi
      sqlite
      xz
      bzip2
      libuuid
      glib
      curl
      libxml2

      # Runtime libraries for Playwright's bundled Chromium (e2e tests). The
      # downloaded chrome-headless-shell uses the plain glibc loader, so these
      # are exposed through LD_LIBRARY_PATH by bunWithNativeLibraries for Bun
      # test commands and their children. Other runtimes still need a scoped
      # LD_LIBRARY_PATH=$NIX_LD_LIBRARY_PATH when launching these binaries.
      nss
      nspr
      atk
      at-spi2-atk
      at-spi2-core
      cups
      dbus
      libdrm
      libgbm
      libxkbcommon
      expat
      alsa-lib
      pango
      cairo
      gtk3
      gdk-pixbuf
      fontconfig
      freetype
      systemd # libudev.so.1
      libx11
      libxcb
      libxcomposite
      libxdamage
      libxext
      libxfixes
      libxrandr
      libxrender
      libxtst
      libxi
      libxcursor
      libxscrnsaver
      libxshmfence
    ];
  };

  networking.hostName = "nixos";
  networking.networkmanager = {
    enable = true;
    plugins = with pkgs; [
      networkmanager-openconnect
    ];
  };
  networking.firewall = {
    enable = true;
    allowedTCPPorts = [ 22 ];
  };

  services.tailscale = {
    enable = true;
    openFirewall = true;
  };

  time.timeZone = "Europe/Oslo";
  i18n.defaultLocale = "en_US.UTF-8";

  boot.loader.systemd-boot.enable = true;
  # Keep the current system and two recent rollback choices in the boot menu.
  boot.loader.systemd-boot.configurationLimit = 3;
  boot.loader.efi.canTouchEfiVariables = true;

  # Permit the daily fstrim service to reach the encrypted root filesystem.
  # Accepted tradeoff: unused-block layout is visible; file contents stay encrypted.
  boot.initrd.luks.devices.cryptroot.allowDiscards = true;
  # Encrypt in the submitting process instead of dm-crypt's kcryptd queues.
  # The queues add latency on SSDs and hand I/O to kernel threads, so a
  # background job's priority no longer applies once it reaches the disk.
  # Takes effect after a reboot (initrd).
  boot.initrd.luks.devices.cryptroot.bypassWorkqueues = true;
  # Reduce metadata writes and ext4 journal flushes on the DRAM-less QLC SSD.
  fileSystems."/".options = [ "noatime" "lazytime" "commit=30" ];
  # Disable zswap (CachyOS enables it by default, which double-compresses pages
  # into zswap before zram0) and use THP=madvise to avoid compaction stalls.
  boot.kernelParams = [
    "zswap.enabled=0"
    "transparent_hugepage=madvise"
  ];
  # BFQ is a module on this kernel; load it so the udev rule below can select it.
  boot.kernelModules = [ "bfq" ];

  # Retain useful native cores without allowing a browser/Electron renderer crash to
  # saturate RAM and disk for minutes. Browser wrappers additionally disable their
  # kernel core dumps; Chromium Crashpad still records its compact minidumps.
  systemd.coredump.enable = true;
  systemd.coredump.settings.Coredump = {
    Storage = "external";
    Compress = "yes";
    ProcessSizeMax = "512M";
    ExternalSizeMax = "512M";
    MaxUse = "2G";
  };
  # Bound systemd-journald disk usage (had grown to ~1.9 GiB on the QLC SSD).
  services.journald.settings.Journal = {
    SystemMaxUse = "200M";
  };

  hardware.enableRedistributableFirmware = true;
  hardware.cpu.intel.updateMicrocode = true;

  powerManagement.enable = true;
  services.power-profiles-daemon.enable = true;

  # Bound buffered-write bursts on the encrypted NVMe root. During the
  # 2026-09-12 stalls, dirty pages exceeded 690 MiB with ample RAM available.
  # These are writeback thresholds, not hard memory or disk bandwidth limits.
  boot.kernel.sysctl = {
    "vm.dirty_background_bytes" = 64 * 1024 * 1024;
    "vm.dirty_bytes" = 256 * 1024 * 1024;
    # Swap is zram only (see below), so swapping is a cheap in-RAM
    # compression rather than disk IO. Favour it over dropping page cache
    # (program code), which must be re-read from the encrypted disk.
    "vm.swappiness" = 180;
    "vm.page-cluster" = 0;
    # Keep ~1.25 % (~190 MiB) of RAM as kswapd headroom so interactive bursts
    # (e.g. launching a browser) don't stall in synchronous direct reclaim.
    "vm.watermark_scale_factor" = 125;
    "vm.watermark_boost_factor" = 0;
    # Retain dentries and inodes longer to avoid repeated encrypted QLC walks.
    "vm.vfs_cache_pressure" = 50;
    # Prevent periodic background compaction stalls on the desktop.
    "vm.compaction_proactiveness" = 0;
  };

  # --- Out-of-memory handling ---------------------------------------------
  # On 2026-07-07 a memory spike drove free swap to ~0; a heap allocation in
  # Hyprland then failed and the compositor segfaulted, tearing down the whole
  # graphical session (looked like a spontaneous "crash + logout"). Several
  # layers now guard against a repeat:

  # 1. zram: fast, compressed, RAM-backed swap, sized to all of RAM. zstd
  #    compresses this workload ~3-4x, so it holds far more than it costs.
  zramSwap = {
    enable = true;
    memoryPercent = 100;
  };

  # 2. No on-disk swap. A 16 GiB swapfile on the LUKS root was used as
  #    overflow past zram, but on 2026-11-15 it turned memory pressure into
  #    multi-minute freezes: earlyoom never fired (swap stayed ~85% free) while
  #    IO pressure sat at ~80% "full" from swap and evicted program code being
  #    paged back in from disk. A quick OOM kill beats a frozen desktop.
  swapDevices = [ ];

  # 2b. MGLRU thrashing protection: if the pages used in the last second can't
  #     be kept in RAM, the kernel OOM-kills instead of thrashing (ChromeOS
  #     uses the same 1000 ms). Backstop for when earlyoom's thresholds lag.
  systemd.tmpfiles.rules = [
    "w- /sys/kernel/mm/lru_gen/min_ttl_ms - - - - 1000"
    # Apply immediately on switch as well as via boot.kernelParams.
    "w- /sys/module/zswap/parameters/enabled - - - - 0"
    "w- /sys/kernel/mm/transparent_hugepage/enabled - - - - madvise"
    "w- /sys/kernel/mm/transparent_hugepage/defrag - - - - defer+madvise"
    # Boost Intel HWP clocks immediately for interactive / I/O-bound wakeups.
    "w- /sys/devices/system/cpu/intel_pstate/hwp_dynamic_boost - - - - 1"
    # Disable BFQ's 8 ms spinning-disk slice_idle on NVMe and bound readahead.
    "w- /sys/block/nvme0n1/queue/iosched/slice_idle - - - - 0"
    "w- /sys/block/nvme0n1/queue/read_ahead_kb - - - - 128"
    # /tmp is on the LUKS root, not tmpfs, and nothing aged it out: by
    # 2026-11-15 test fixtures and browser profiles had grown it to 32 GiB
    # and 57k entries. systemd-tmpfiles-clean.timer (daily) now removes
    # anything untouched for 3 days.
    "d /tmp 1777 root root 3d"
  ];

  # 3. earlyoom: shed a memory hog before RAM and swap are exhausted.
  #    SIGTERM at 10% available RAM / 50% free swap (SIGKILL at half of each).
  #    Both must hold. The swap bar is generous because zram uses RAM itself:
  #    RAM can run out while zram still reports plenty of free space.
  #    --ignore excludes the compositor and core session processes; --avoid
  #    only lowers their selection score and does not guarantee protection.
  #    Never use -g here: apps launched by Hyprland share its process group.
  #    On 2026-10-12 earlyoom selected a Helium renderer but signalled that
  #    entire group, ending the graphical session and all its applications.
  services.earlyoom = {
    enable = true;
    freeMemThreshold = 10;
    freeSwapThreshold = 50;
    enableNotifications = true; # desktop notification naming the killed process
    extraArgs = [
      "--ignore"
      "(Hyprland|hyprlock|wayland-wm|uwsm|Xwayland|systemd|sd-pam|gnome-keyring|pipewire|wireplumber|dbus|sshd)"
      "--prefer"
      "(helium|chrome|chromium|electron|claude|codex|bun)"
    ];
  };

  # Run a single userspace OOM guard. systemd-oomd (on by default) acts on
  # cgroup PSI pressure and did not intervene in time on 2026-07-07; running it
  # alongside earlyoom means two daemons with different policies both killing
  # processes. Let earlyoom (tuned above) be the sole guard.
  systemd.oomd.enable = false;

  # 4. Keep Claude Desktop alive when the kernel OOM-kills one of its children.
  #    The app, its sessions, terminals and dev servers share one systemd scope,
  #    and the default OOMPolicy=stop ends the whole scope when any process in
  #    it is OOM-killed. On 2026-12-15 the kernel killed a single tsc and
  #    systemd then stopped the app and every session with it.
  #    The scope name ends in the app's PID, so this is a prefix drop-in that
  #    matches app-com.anthropic.Claude-<pid>.scope.
  systemd.user.units."app-com.anthropic.Claude-.scope" = {
    overrideStrategy = "asDropin";
    text = ''
      [Scope]
      OOMPolicy=continue
    '';
  };
  # ------------------------------------------------------------------------
  # Use sched_ext (scx_lavd) on the CachyOS kernel for low-latency desktop
  # interactivity and hybrid Alder Lake P/E-core awareness.
  services.scx-loader = {
    enable = true;
    config = {
      default_sched = "scx_lavd";
      default_mode = "Auto";
    };
  };
  services.irqbalance.enable = true;
  services.thermald.enable = true;
  services.upower = {
    enable = true;
    usePercentageForPolicy = true;
    percentageLow = 15;
    percentageCritical = 8;
    percentageAction = 5;
    criticalPowerAction = "Suspend";
    allowRiskyCriticalPowerAction = true;
  };
  services.fwupd.enable = true;
  services.fstrim.enable = true;
  # Why: the Micron 2210 is DRAM-less QLC. Worktree builds and dev caches write and
  # delete several GB a day, and until a trim the drive treats deleted blocks as
  # live, which shrinks its SLC cache. On 2026-12-04, four days after the last
  # weekly trim, it served ~80 IOPS at 75-95 ms reads and up to 920 ms writes
  # while the desktop froze.
  services.fstrim.interval = "daily";

  services.logind.settings.Login = {
    HandleLidSwitch = "suspend";
    HandleLidSwitchExternalPower = "suspend";
    HandleLidSwitchDocked = "suspend";
    HandlePowerKey = "suspend";
    HandlePowerKeyLongPress = "poweroff";
  };

  security.pam.services.hyprlock = { };

  systemd.services.battery-charge-threshold = {
    description = "Limit battery charging to preserve battery health";
    wantedBy = [ "multi-user.target" ];
    after = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      threshold=/sys/class/power_supply/BAT0/charge_control_end_threshold
      if [ -w "$threshold" ]; then
        echo 80 > "$threshold"
      fi
    '';
  };

  systemd.services.power-profile-auto = {
    description = "Set power profile based on AC state";
    wantedBy = [ "graphical.target" ];
    wants = [ "power-profiles-daemon.service" ];
    after = [ "power-profiles-daemon.service" ];
    serviceConfig.Type = "oneshot";
    script = ''
      ac_online=0
      for supply in /sys/class/power_supply/*; do
        if [ -r "$supply/type" ] && [ "$(cat "$supply/type")" = "Mains" ] && [ -r "$supply/online" ]; then
          ac_online="$(cat "$supply/online")"
          break
        fi
      done

      battery_cap=100
      for supply in /sys/class/power_supply/*; do
        if [ -r "$supply/type" ] && [ "$(cat "$supply/type")" = "Battery" ] && [ -r "$supply/capacity" ]; then
          battery_cap="$(cat "$supply/capacity")"
          break
        fi
      done

      if [ "$ac_online" = "1" ]; then
        profile=performance
      elif [ "$battery_cap" -le 20 ] 2>/dev/null; then
        profile=power-saver
      else
        profile=balanced
      fi

      for attempt in $(seq 1 20); do
        if ${pkgs.power-profiles-daemon}/bin/powerprofilesctl list | grep -Eq "^\\*? *$profile:"; then
          ${pkgs.power-profiles-daemon}/bin/powerprofilesctl set "$profile"
          exit 0
        fi
        sleep 0.5
      done

      echo "Power profile '$profile' is not available" >&2
      ${pkgs.power-profiles-daemon}/bin/powerprofilesctl list >&2 || true
    '';
  };

  services.udev.extraRules = ''
    SUBSYSTEM=="power_supply", ATTR{type}=="Mains", RUN+="${pkgs.systemd}/bin/systemctl --no-block start power-profile-auto.service"
    # BFQ, not mq-deadline: mq-deadline honours ionice classes but not cgroup
    # I/O weights, so a test database in Docker wrote at the same priority as
    # the desktop and froze it (2026-12-01, IO pressure ~70 % "full"). BFQ
    # gives interactive processes priority by itself, honours IOWeight
    # (containers.slice below) and detects jbd2 journal waits, unlike the
    # io.max caps that stalled the journal on 2026-11-15. Revert to
    # "mq-deadline" here if builds become disk-bound.
    ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="nvme0n1", ATTR{queue/scheduler}="bfq", ATTR{queue/iosched/slice_idle}="0", ATTR{queue/iosched/low_latency}="1", ATTR{queue/read_ahead_kb}="128"
  '';

  virtualisation.docker = {
    enable = true;
    enableOnBoot = true;
    # Containers (local Postgres, MinIO, test harnesses) run below the desktop.
    # No dash in the name: systemd nests "docker-low.slice" under docker.slice,
    # where its weight only competes with siblings, not with user.slice.
    daemon.settings.cgroup-parent = "containers.slice";
  };
  # Weights, not caps: containers get the disk and CPU freely when the desktop
  # is idle and yield a quarter share when it is busy.
  systemd.slices.containers.sliceConfig = {
    IOWeight = 25;
    CPUWeight = 25;
  };

  virtualisation.podman = {
    enable = true;
    # Docker (above) already owns the `docker` command and /run/docker.sock, so
    # leave dockerCompat/dockerSocket off — enabling them would collide with
    # virtualisation.docker. Podman runs rootless by default, no group needed.
    defaultNetwork.settings.dns_enabled = true; # container name DNS on the default net
  };

  users.users.adrian = {
    isNormalUser = true;
    description = "Adrian";
    extraGroups = [ "wheel" "networkmanager" "audio" "video" "input" "docker" ];
    shell = pkgs.zsh;
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMkyIDP02Cr7ZLEyyyJWFq6G7mwfs7JYr1siqYh3ev+q adrian@Mac.lan"
    ];
  };

  security.sudo.wheelNeedsPassword = true;

  programs.dconf.enable = true;
  programs.zsh.enable = true;
  programs.hyprland = {
    enable = true;
    withUWSM = true;
    xwayland.enable = true;
  };
  xdg.portal = {
    enable = true;
    extraPortals = with pkgs; [
      xdg-desktop-portal-termfilechooser
    ];
    config = {
      common = {
        default = [ "hyprland" "gtk" ];
        "org.freedesktop.impl.portal.FileChooser" = [ "termfilechooser" ];
        "org.freedesktop.impl.portal.Secret" = [ "gnome-keyring" ];
      };
      hyprland = {
        default = [ "hyprland" "gtk" ];
        "org.freedesktop.impl.portal.FileChooser" = [ "termfilechooser" ];
        "org.freedesktop.impl.portal.Secret" = [ "gnome-keyring" ];
      };
    };
  };

  services.xserver.xkb = {
    layout = "drix";
    variant = "";
    options = "caps:swapescape,ctrl:swap_lalt_lctl";
    extraLayouts.drix = {
      description = "English custom Norwegian letters";
      languages = [ "eng" ];
      symbolsFile = ./xkb/drix;
    };
  };

  hardware.graphics = {
    enable = true;
    enable32Bit = true;
  };

  hardware.bluetooth = {
    enable = true;
    powerOnBoot = true;
  };
  services.blueman = {
    enable = true;
  };

  services.gnome.gnome-keyring.enable = true;
  security.pam.services.login.enableGnomeKeyring = true;
  programs.seahorse.enable = true;

  security.rtkit.enable = true;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
    wireplumber.enable = true;
  };

  services.openssh = {
    enable = true;
    openFirewall = true;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "no";
      X11Forwarding = false;
    };
  };

  environment.sessionVariables = {
    NIXOS_OZONE_WL = "1";
    GTK_USE_PORTAL = "1";
    XDG_CURRENT_DESKTOP = "Hyprland";
    XDG_SESSION_DESKTOP = "Hyprland";
    XDG_SESSION_TYPE = "wayland";
    # Keep LD_LIBRARY_PATH scoped to development commands that need it.
    # A global override shadows Hyprland's bundled C++ runtime and breaks login.
  };

  fonts.packages = with pkgs; [
    nerd-fonts.meslo-lg
  ];

  environment.systemPackages = with pkgs; [
    git
    gh
    vim
    neovim
    zed-editor
    (writeShellScriptBin "zed" ''
      exec ${zed-editor}/bin/zeditor "$@"
    '')
    curl
    wget
    jq
    zip
    unzip
    poppler-utils
    ripgrep
    fd
    google-cloud-sdk
    azure-cli
    # psql and PostGIS tooling for the local development databases.
    (postgresql_18.withPackages (ps: [ ps.postgis ]))
    fastfetch
    btop
    pciutils
    powertop
    upower
    (writeShellScriptBin "caffeinate" ''
      usage() {
        echo "Usage: caffeinate [-dimsu] [-t seconds] [-w pid] [command [args...]]"
      }

      timeout_seconds=""
      wait_pid=""

      if [[ "''${1:-}" == "--help" ]]; then
        usage
        exit 0
      fi

      while getopts ":dimsut:w:h" option; do
        case "$option" in
          d|i|m|s|u)
            # Compatibility flags from macOS caffeinate. On Hyprland,
            # one idle+sleep inhibitor covers the corresponding behavior.
            ;;
          t)
            timeout_seconds="$OPTARG"
            ;;
          w)
            wait_pid="$OPTARG"
            ;;
          h)
            usage
            exit 0
            ;;
          :)
            echo "caffeinate: option -$OPTARG requires an argument" >&2
            usage >&2
            exit 2
            ;;
          \?)
            echo "caffeinate: unknown option -$OPTARG" >&2
            usage >&2
            exit 2
            ;;
        esac
      done
      shift $((OPTIND - 1))

      inhibit=(
        ${systemd}/bin/systemd-inhibit
        --what=idle:sleep
        --who=caffeinate
        --why="caffeinate is keeping the session awake"
        --mode=block
      )

      if [[ -n "$wait_pid" ]]; then
        exec "''${inhibit[@]}" ${bash}/bin/bash -c \
          'while kill -0 "$1" 2>/dev/null; do sleep 1; done' \
          caffeinate "$wait_pid"
      elif [[ "$#" -gt 0 ]]; then
        exec "''${inhibit[@]}" "$@"
      elif [[ -n "$timeout_seconds" ]]; then
        ${coreutils}/bin/timeout "$timeout_seconds" \
          "''${inhibit[@]}" ${coreutils}/bin/sleep infinity
        status="$?"
        [[ "$status" -eq 124 ]] && exit 0
        exit "$status"
      else
        exec "''${inhibit[@]}" ${coreutils}/bin/sleep infinity
      fi
    '')

    ghostty
    alacritty
    yazi
    google-chrome
    firefox
    heliumBrowser
    meetSafe
    meetSafeDesktop
    rofi
    waybar
    mako
    libnotify
    hyprpaper
    hyprlock
    hypridle
    nwg-displays
    kanshi

    grim
    slurp
    swappy
    wl-clipboard
    cliphist
    socat
    wtype

    brightnessctl
    pamixer
    pavucontrol
    networkmanagerapplet
    networkmanager_dmenu
    openconnect
    tigervnc
    (writeShellScriptBin "vnc-mac-mini" ''
      exec ${tigervnc}/bin/vncviewer \
        -via adrian@100.75.174.48 \
        "$@" \
        localhost:0
    '')
    blueman
    bitwarden-desktop
    bitwarden-cli
    rbw
    rofi-rbw
    libreoffice
    libsecret
    seahorse

    rclone
    pay-respects
    codex
    codex-desktop
    claude-code
    claude-desktop-fhs
    antigravity-hub
    uv
    python3
    smartmontools
    cryptsetup
    pnpm
    bunWithNativeLibraries
    rustup
    spotify-player

    alsa-utils
    sox
  ];

  # Set this to the NixOS release used for the first install.
  system.stateVersion = "25.11";
}
