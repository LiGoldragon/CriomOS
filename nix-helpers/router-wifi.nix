# The Wi-Fi a router serves, as its own record declares it: read by the router
# that serves it and by the machines that join it.
{ cluster, routerInterfaces }:
{
  networkName =
    routerInterfaces.ssid or routerInterfaces.wirelessNetworkName or "${cluster}.criome";
}
