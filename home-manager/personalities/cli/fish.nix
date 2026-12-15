{pkgs, ...}: let
  ykcs11Lib =
    if pkgs.stdenv.hostPlatform.isDarwin
    then "${pkgs.yubico-piv-tool}/lib/libykcs11.dylib"
    else "${pkgs.yubico-piv-tool}/lib/libykcs11.so";
in {
  home.packages = with pkgs; [fd];
  programs.fish = {
    enable = true;
    shellAliases = {
      yssh = "${pkgs.openssh}/bin/ssh-add -s ${ykcs11Lib}";
      tssh =
        if pkgs.stdenv.hostPlatform.isLinux
        then "${pkgs.openssh}/bin/ssh-add -s ${pkgs.tpm2-pkcs11}/lib/libtpm2_pkcs11.so"
        else "echo Not supported.";
    };
    functions = {
      fish_greeting = "";
      __fish_command_not_found_handler = {
        body = "__fish_default_command_not_found_handler $argv[1]";
        onEvent = "fish_command_not_found";
      };
      gitignore = "curl -sL https://www.gitignore.io/api/$argv";
    };
  };
  catppuccin.fish.enable = true;

  # atuin owns Ctrl-R for history search; fzf's fish integration is intentionally
  # not enabled to avoid both binding Ctrl-R.
  programs.atuin = {
    enable = true;
    enableFishIntegration = true;
    daemon.enable = true;
    flags = ["--disable-up-arrow"];
    settings = {
      auto_sync = true;
      sync_frequency = "5m";
      sync_address = "https://api.atuin.sh";
      search_mode = "fuzzy";
      filter_mode_shell_up_key_binding = "directory";
      style = "compact";
      # Capture agent sessions for `atuin threads`, `atuin resume`, and MCP.
      threads.enabled = true;
    };
  };
  catppuccin.atuin.enable = true;
}
