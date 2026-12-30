// SPDX-License-Identifier: GPL-2.0-only
#include <linux/module.h>
#include <linux/netdevice.h>
#include <linux/of_address.h>
#include <linux/phy.h>

#define RTL8211F_ID 0x001cc916
#define RTL8211F_LED_PAGE 0xd04
#define RTL8211F_LCR 0x10
#define RTL8211F_EEELCR 0x11

static int seavo_netdev_event(struct notifier_block *notifier,
			     unsigned long event, void *data)
{
	struct net_device *netdev = netdev_notifier_info_to_dev(data);
	struct phy_device *phy = netdev->phydev;
	struct device *parent = netdev->dev.parent;
	struct resource regs;
	u16 led;
	int ret;

	if (event != NETDEV_UP || !phy ||
	    phy->phy_id != RTL8211F_ID || !parent || !parent->of_node ||
	    of_address_to_resource(parent->of_node, 0, &regs))
		return NOTIFY_DONE;

	switch (regs.start) {
	case 0xfe1b0000:
		led = 0xc160;
		break;
	case 0xfe1c0000:
		led = 0x8150;
		break;
	default:
		return NOTIFY_DONE;
	}

	ret = phy_write_paged(phy, RTL8211F_LED_PAGE, RTL8211F_LCR, led);
	if (!ret)
		ret = phy_modify_paged(phy, RTL8211F_LED_PAGE, RTL8211F_EEELCR,
				       0x7fff, 0);
	if (ret)
		netdev_warn(netdev, "CB-A01-A PHY LED setup failed: %d\n", ret);
	else
		netdev_info(netdev, "CB-A01-A PHY LEDs set to 0x%04x\n", led);

	return NOTIFY_DONE;
}

static struct notifier_block seavo_netdev = {
	.notifier_call = seavo_netdev_event,
};

static int __init seavo_phy_init(void)
{
	if (!of_machine_is_compatible("seavo,cb-a01-a"))
		return -ENODEV;

	return register_netdevice_notifier(&seavo_netdev);
}
module_init(seavo_phy_init);

static void __exit seavo_phy_exit(void)
{
	unregister_netdevice_notifier(&seavo_netdev);
}
module_exit(seavo_phy_exit);

MODULE_DESCRIPTION("SEAVO CB-A01-A RTL8211F RJ45 LED setup");
MODULE_LICENSE("GPL");
