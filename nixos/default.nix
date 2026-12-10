{ pkgs, ... }:
{
  programs.git.enable = true;
  programs.zsh.enable = true;

  environment.systemPackages = with pkgs; [
    bat btop curl dnsutils duf dust eza fd fzf gdu htop inxi iproute2 iptraf-ng
    lazydocker lazygit mc mtr neomutt neovim python3 ripgrep rsync sl tcpdump
    tealdeer tmux unzip wget zoxide
  ];
  fonts.packages = [ pkgs.nerd-fonts.meslo-lg ];

  environment.etc = {
    "dotfiles/oh-my-zsh".source = "${pkgs.oh-my-zsh}/share/oh-my-zsh";
    "dotfiles/custom/plugins/zsh-autosuggestions".source =
      "${pkgs.zsh-autosuggestions}/share/zsh/plugins/zsh-autosuggestions";
    "dotfiles/custom/plugins/zsh-syntax-highlighting/zsh-syntax-highlighting.plugin.zsh".text = ''
      source ${pkgs.zsh-syntax-highlighting}/share/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh
    '';
    "dotfiles/custom/themes/powerlevel10k".source =
      "${pkgs.zsh-powerlevel10k}/share/zsh/themes/powerlevel10k";
  };
}
