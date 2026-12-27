{ testers, nixosModule, openssh, sshpass, writeShellScript, macosRelease ? "ventura" }:
let
  releases = import ./releases.nix;
  release = releases.${macosRelease};
  serviceName = "macos-${macosRelease}";
in
testers.nixosTest {
  name = serviceName;
  nodes = {
    machine = { config, ... }: {
      virtualisation.memorySize = 10240;
      imports = [ nixosModule ];
      environment.systemPackages = [ openssh sshpass ];
      networking.firewall.allowedTCPPorts = [ 5900 "${toString config.services.${serviceName}.sshPort}" ];
      networking.firewall.enable = false;
      services.${serviceName} = {
        enable = true;
        cores = 1;
        threads = 1;
        mem = "6G";
        vncListenAddr = "0.0.0.0";
        extraQemuFlags = [ "-nographic" ];
        sshPort = 2021;
      };
    };
  };
  testScript = { nodes, ... }: let
    expectedProductVersion = release.expectedProductVersion;
    sshPort = toString nodes.machine.config.services.${serviceName}.sshPort;
    getProductVersion = writeShellScript "getProductVersion.sh" ''
      # Should return stdout like "ProductVersion:            13.6"
      sshpass -p admin ssh -o StrictHostKeyChecking=no -p ${sshPort} admin@127.0.0.1 sw_vers | grep ProductVersion | awk '{print $2}'
    '';
    waitForSSH = writeShellScript "waitForSSH.sh" ''
      # Wait until a successful ssh-keyscan
      while ! ssh-keyscan -p ${sshPort} 127.0.0.1; do
          sleep 3
          echo "SSH not ready" >&2
      done
      echo "SSH ready!" >&2
    '';
  in ''
    start_all()
    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("${serviceName}.service")
    machine.wait_for_open_port(${sshPort})
    machine.succeed("${waitForSSH}")
    with subtest("Check that the macOS ${release.displayName} machine returns ProductVersion ${expectedProductVersion} via SSH"):
        received_version = machine.succeed("${getProductVersion}")
        print(f"Received ProductVersion: {received_version}")
        assert "${expectedProductVersion}" in received_version, \
          f"Expected '${expectedProductVersion}', but got '{received_version}'"
  '';
}
