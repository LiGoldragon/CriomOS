# The host assignments below move to the cluster data when its design has a place for them.
{
  chips = {
    AX211 = {
      cisCentral = true;
      cisPeripheral = true;
    };
    AX201 = {
      cisCentral = false;
      cisPeripheral = false;
    };
  };
  bluezSettings = {
    ControllerMode = "dual";
    Experimental = true;
    KernelExperimental = "6fbaf188-05e0-496a-9885-d6ddfdb4e03e";
  };

  # Controller identities and CIS roles read on these machines on 29 December 2026.
  hosts.goldragon = {
    ouranos = "AX211";
    zeus = "AX201";
  };
}
