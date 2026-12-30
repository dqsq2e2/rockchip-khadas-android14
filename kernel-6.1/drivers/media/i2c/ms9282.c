// SPDX-License-Identifier: GPL-2.0
/*
 * MacroSilicon MS9282 VGA-to-HDMI bridge driver for Techvision TVI2211R.
 * Drives the MS9282 on I2C6 @ 0x49 feeding LT6911UXC -> CSI4 -> VICAP,
 * and exports /sys/class/vga-in/vgain_resolution compatible with stock tooling.
 */

#include <linux/delay.h>
#include <linux/device.h>
#include <linux/gpio/consumer.h>
#include <linux/i2c.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/of.h>
#include <linux/workqueue.h>

#define MS9282_REG_CHIP_ID		0x0001
#define MS9282_CHIP_ID_VAL		0x28

struct ms9282_reg_mask_val {
	u16 reg;
	u8 mask;
	u8 val;
};

/* Verified TVI2211R MS9282 VFE ADC initialization sequence */
static const struct ms9282_reg_mask_val ms9282_vfe_adc_init[] = {
	{ 0x0273, 0x3f, 0x10 },
	{ 0x0274, 0x3f, 0x10 },
	{ 0x0275, 0x3f, 0x10 },
	{ 0x0270, 0x1f, 0x12 },
	{ 0x0271, 0x1f, 0x12 },
	{ 0x0272, 0x1f, 0x12 },
	{ 0x027f, 0xff, 0xcc },
	{ 0x0280, 0x0f, 0x0c },
	{ 0x0281, 0x77, 0x77 },
	{ 0x0282, 0x07, 0x07 },
	{ 0x027d, 0xff, 0x00 },
	{ 0x027e, 0x0f, 0x00 },
	{ 0x0277, 0x70, 0x70 },
	{ 0x0285, 0x16, 0x00 },
	{ 0x0284, 0xff, 0x00 },
	{ 0x027b, 0x1f, 0x1f },
	{ 0x027a, 0x07, 0x00 },
};

/* Verified TVI2211R MS9282 VGA Sync Processor initialization sequence */
static const struct ms9282_reg_mask_val ms9282_vga_sp_init[] = {
	{ 0x0057, 0x07, 0x03 },
	{ 0x0073, 0x08, 0x08 },
	{ 0x008d, 0x35, 0x14 },
	{ 0x008e, 0xc5, 0xc4 },
	{ 0x008f, 0x03, 0x00 },
	{ 0x0097, 0xff, 0x10 },
	{ 0x0098, 0x1f, 0x00 },
	{ 0x0099, 0xff, 0x30 },
	{ 0x009a, 0x1f, 0x00 },
};

struct ms9282 {
	struct i2c_client *client;
	struct gpio_desc *reset_gpio;
	struct mutex lock;
	struct delayed_work poll_work;
	u8 chip_id;
	u16 htotal;
	u16 vtotal;
	bool signal_valid;
};

static struct ms9282 *g_ms9282;
static struct class *vgain_class;

static int ms9282_read8(struct i2c_client *client, u16 reg, u8 *val)
{
	u8 addr[2] = { reg & 0xff, (reg >> 8) & 0xff };
	struct i2c_msg msgs[2] = {
		{
			.addr = client->addr,
			.flags = 0,
			.len = 2,
			.buf = addr,
		},
		{
			.addr = client->addr,
			.flags = I2C_M_RD,
			.len = 1,
			.buf = val,
		},
	};
	int ret;

	ret = i2c_transfer(client->adapter, msgs, 2);
	if (ret != 2)
		return ret < 0 ? ret : -EIO;
	return 0;
}

static int ms9282_write8(struct i2c_client *client, u16 reg, u8 val)
{
	u8 buf[3] = { reg & 0xff, (reg >> 8) & 0xff, val };
	int ret;

	ret = i2c_master_send(client, buf, 3);
	if (ret != 3)
		return ret < 0 ? ret : -EIO;
	return 0;
}

static int ms9282_update_bits(struct i2c_client *client, u16 reg, u8 mask, u8 val)
{
	u8 cur = 0, nxt;
	int ret;

	if (mask == 0xff)
		return ms9282_write8(client, reg, val);

	ret = ms9282_read8(client, reg, &cur);
	if (ret)
		return ret;
	nxt = (cur & ~mask) | (val & mask);
	return ms9282_write8(client, reg, nxt);
}

static int ms9282_apply_table(struct i2c_client *client,
			      const struct ms9282_reg_mask_val *tbl, size_t n)
{
	size_t i;
	int ret;

	for (i = 0; i < n; i++) {
		ret = ms9282_update_bits(client, tbl[i].reg, tbl[i].mask, tbl[i].val);
		if (ret)
			return ret;
	}
	return 0;
}

static int ms9282_hw_init(struct ms9282 *ms)
{
	int ret;

	/* Enable digital blocks and pulse sync processor reset */
	ret = ms9282_update_bits(ms->client, 0x0004, 0x05, 0x05);
	if (ret)
		return ret;
	ms9282_update_bits(ms->client, 0x0008, 0x04, 0x00);
	msleep(2);
	ms9282_update_bits(ms->client, 0x0008, 0x0c, 0x0c);
	ms9282_write8(ms->client, 0x000b, 0x02);

	ret = ms9282_apply_table(ms->client, ms9282_vfe_adc_init,
				 ARRAY_SIZE(ms9282_vfe_adc_init));
	if (ret)
		return ret;

	ret = ms9282_apply_table(ms->client, ms9282_vga_sp_init,
				 ARRAY_SIZE(ms9282_vga_sp_init));
	if (ret)
		return ret;

	/* Enable VGA RGB channel power and HDMI TX output stage */
	ms9282_write8(ms->client, 0x02a0, 0x33);
	ms9282_write8(ms->client, 0x02a1, 0x03);
	return 0;
}

static void ms9282_poll_work(struct work_struct *work)
{
	struct ms9282 *ms = container_of(to_delayed_work(work),
					 struct ms9282, poll_work);
	u8 st = 0, ht_lo = 0, ht_hi = 0, vt_lo = 0, vt_hi = 0;

	mutex_lock(&ms->lock);
	if (!ms9282_read8(ms->client, 0x0041, &st)) {
		bool present = (st & 0x03) == 0x03;

		if (present) {
			ms9282_read8(ms->client, 0x0044, &ht_lo);
			ms9282_read8(ms->client, 0x0045, &ht_hi);
			ms9282_read8(ms->client, 0x0046, &vt_lo);
			ms9282_read8(ms->client, 0x0047, &vt_hi);
			ms->htotal = ((u16)(ht_hi & 0x1f) << 8) | ht_lo;
			ms->vtotal = ((u16)(vt_hi & 0x0f) << 8) | vt_lo;
			ms->signal_valid = (ms->htotal >= 640 && ms->vtotal >= 480);
		} else {
			ms->htotal = 0;
			ms->vtotal = 0;
			ms->signal_valid = false;
		}
	}
	mutex_unlock(&ms->lock);

	schedule_delayed_work(&ms->poll_work, msecs_to_jiffies(1000));
}

static ssize_t vgain_resolution_show(struct class *cls,
				     struct class_attribute *attr,
				     char *buf)
{
	ssize_t len;

	if (!g_ms9282)
		return sysfs_emit(buf, "false\n");

	mutex_lock(&g_ms9282->lock);
	if (g_ms9282->signal_valid)
		len = sysfs_emit(buf, "%ux%u\n", g_ms9282->htotal, g_ms9282->vtotal);
	else
		len = sysfs_emit(buf, "false\n");
	mutex_unlock(&g_ms9282->lock);
	return len;
}
static CLASS_ATTR_RO(vgain_resolution);

static ssize_t chip_id_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct ms9282 *ms = i2c_get_clientdata(to_i2c_client(dev));

	return sysfs_emit(buf, "0x%02x\n", ms->chip_id);
}
static DEVICE_ATTR_RO(chip_id);

static struct attribute *ms9282_attrs[] = {
	&dev_attr_chip_id.attr,
	NULL,
};
ATTRIBUTE_GROUPS(ms9282);

static int ms9282_probe(struct i2c_client *client)
{
	struct device *dev = &client->dev;
	struct ms9282 *ms;
	u8 id = 0;
	int ret, tries;

	ms = devm_kzalloc(dev, sizeof(*ms), GFP_KERNEL);
	if (!ms)
		return -ENOMEM;

	ms->client = client;
	mutex_init(&ms->lock);
	INIT_DELAYED_WORK(&ms->poll_work, ms9282_poll_work);
	i2c_set_clientdata(client, ms);

	ms->reset_gpio = devm_gpiod_get_optional(dev, "reset", GPIOD_OUT_HIGH);
	if (IS_ERR(ms->reset_gpio))
		return dev_err_probe(dev, PTR_ERR(ms->reset_gpio), "reset gpio\n");

	if (ms->reset_gpio) {
		gpiod_set_value_cansleep(ms->reset_gpio, 1);
		msleep(20);
		gpiod_set_value_cansleep(ms->reset_gpio, 0);
		msleep(50);
	}

	ret = -ENODEV;
	for (tries = 0; tries < 5; tries++) {
		if (!ms9282_read8(client, MS9282_REG_CHIP_ID, &id) &&
		    id == MS9282_CHIP_ID_VAL) {
			ret = 0;
			break;
		}
		msleep(20);
	}
	if (ret) {
		dev_err(dev, "MS9282 not detected at 0x%02x (id=0x%02x)\n",
			client->addr, id);
		return ret;
	}
	ms->chip_id = id;

	ret = ms9282_hw_init(ms);
	if (ret) {
		dev_err(dev, "MS9282 init failed (%d)\n", ret);
		return ret;
	}

	g_ms9282 = ms;
	vgain_class = class_create(THIS_MODULE, "vga-in");
	if (!IS_ERR(vgain_class)) {
		if (class_create_file(vgain_class, &class_attr_vgain_resolution))
			dev_warn(dev, "failed to create vgain_resolution sysfs\n");
	} else {
		vgain_class = NULL;
	}

	dev_info(dev, "MS9282 VGA-to-HDMI bridge ready (addr=0x%02x, id=0x%02x)\n",
		 client->addr, ms->chip_id);
	schedule_delayed_work(&ms->poll_work, msecs_to_jiffies(500));
	return 0;
}

static void ms9282_remove(struct i2c_client *client)
{
	struct ms9282 *ms = i2c_get_clientdata(client);

	cancel_delayed_work_sync(&ms->poll_work);
	if (vgain_class) {
		class_remove_file(vgain_class, &class_attr_vgain_resolution);
		class_destroy(vgain_class);
		vgain_class = NULL;
	}
	g_ms9282 = NULL;
}

static const struct of_device_id ms9282_of_match[] = {
	{ .compatible = "macrosilicon,ms9282" },
	{ }
};
MODULE_DEVICE_TABLE(of, ms9282_of_match);

static struct i2c_driver ms9282_driver = {
	.driver = {
		.name = "ms9282",
		.of_match_table = ms9282_of_match,
		.dev_groups = ms9282_groups,
	},
	.probe_new = ms9282_probe,
	.remove = ms9282_remove,
};
module_i2c_driver(ms9282_driver);

MODULE_DESCRIPTION("MacroSilicon MS9282 VGA-to-HDMI bridge driver");
MODULE_LICENSE("GPL");
