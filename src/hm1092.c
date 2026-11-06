// SPDX-License-Identifier: GPL-2.0-only
/*
 * Himax HM1092 1/9" 720p mono/NIR CMOS sensor driver (Windows Hello IR camera).
 *
 * Register sequences and mode timings were recovered from Intel's Windows
 * driver hm1092.sys (Lenovo package n4dim10w, version 70.26100.2.18321), which
 * stores them as 16-byte records { u32 type, u32 addr, u32 val, u32 rsvd },
 * type 1 = 8-bit i2c write, type 0x20 = delay, 0xffff = end of table.
 *
 * Structure follows drivers/media/i2c/ov01a10.c.
 */

#include <linux/acpi.h>
#include <linux/clk.h>
#include <linux/delay.h>
#include <linux/gpio/consumer.h>
#include <linux/i2c.h>
#include <linux/module.h>
#include <linux/pm_runtime.h>
#include <linux/regmap.h>
#include <linux/regulator/consumer.h>

#include <media/v4l2-cci.h>
#include <media/v4l2-ctrls.h>
#include <media/v4l2-device.h>
#include <media/v4l2-fwnode.h>

/*
 * 1296 x 736 @ 30 fps, LLP 1508, FLL 798 -> 36.096 MPix/s.
 * RAW10 over a single D-PHY lane: 360.96 Mbit/s, i.e. 180.48 MHz DDR clock.
 */
#define HM1092_LINK_FREQ_180MHZ		180480000ULL
#define HM1092_SCLK			36096000LL
#define HM1092_DATA_LANES		1
#define HM1092_RGB_DEPTH		10
#define HM1092_MCLK			19200000

/*
 * The ID is two 8-bit registers. The part does not auto-increment across a
 * multi-byte read - a 16-bit read of 0x0000 returns 0x10 then a bus-idle 0xff -
 * so the two halves have to be read separately.
 */
#define HM1092_REG_CHIP_ID_H		CCI_REG8(0x0000)
#define HM1092_REG_CHIP_ID_L		CCI_REG8(0x0001)
#define HM1092_CHIP_ID			0x1092
/* Modules seen so far report the base die ID rather than the marketing name. */
#define HM1092_CHIP_ID_ALT		0x1091

#define HM1092_REG_MODE_SELECT		CCI_REG8(0x0100)
#define HM1092_MODE_STANDBY		0x00
#define HM1092_MODE_STREAMING		0x01

#define HM1092_REG_SW_RESET		CCI_REG8(0x0103)
#define HM1092_SW_RESET			0x01

/* Grouped parameter hold */
#define HM1092_REG_COMMAND_UPDATE	CCI_REG8(0x0104)

#define HM1092_NATIVE_WIDTH		1296
#define HM1092_NATIVE_HEIGHT		736

/*
 * Vertical and horizontal timings. The part has no register auto-increment in
 * either direction, so every 16-bit field is accessed as two 8-bit registers;
 * a CCI_REG16 write is NAKed with -EREMOTEIO.
 */
#define HM1092_REG_VTS_H		CCI_REG8(0x0340)
#define HM1092_REG_VTS_L		CCI_REG8(0x0341)
#define HM1092_REG_HTS_H		CCI_REG8(0x0342)
#define HM1092_REG_HTS_L		CCI_REG8(0x0343)
#define HM1092_VTS_DEF			798
#define HM1092_VTS_MIN			798
#define HM1092_VTS_MAX			0xffff
#define HM1092_HTS_DEF			1508

/* Exposure, in lines */
#define HM1092_REG_EXPOSURE_H		CCI_REG8(0x0202)
#define HM1092_REG_EXPOSURE_L		CCI_REG8(0x0203)
#define HM1092_EXPOSURE_MIN		2
#define HM1092_EXPOSURE_MAX_MARGIN	2
#define HM1092_EXPOSURE_STEP		1
#define HM1092_EXPOSURE_DEF		741

/* Analog gain, 1/16 step */
#define HM1092_REG_ANALOG_GAIN		CCI_REG8(0x0205)
#define HM1092_ANAL_GAIN_MIN		0
#define HM1092_ANAL_GAIN_MAX		0xf0
#define HM1092_ANAL_GAIN_STEP		1
#define HM1092_ANAL_GAIN_DEF		0x20

/* Digital gain, 8.6 fixed point */
#define HM1092_REG_DGTL_GAIN_H		CCI_REG8(0x0207)
#define HM1092_REG_DGTL_GAIN_L		CCI_REG8(0x0208)
#define HM1092_DGTL_GAIN_MIN		0
#define HM1092_DGTL_GAIN_MAX		0x3ff
#define HM1092_DGTL_GAIN_STEP		1
#define HM1092_DGTL_GAIN_DEF		0x100

#define HM1092_REG_TEST_PATTERN		CCI_REG8(0x0601)
#define HM1092_TEST_PATTERN_ENABLE	BIT(0)

#include "hm1092_regs.h"

struct hm1092_mode {
	u32 width;
	u32 height;
	u32 hts;
	u32 vts_def;
	u32 vts_min;
	const struct reg_sequence *regs;
	unsigned int regs_len;
};

static const struct hm1092_mode supported_modes[] = {
	{
		.width = 1296,
		.height = 736,
		.hts = 1508,
		.vts_def = 798,
		.vts_min = 798,
		.regs = hm1092_mode_1296x736_regs,
		.regs_len = ARRAY_SIZE(hm1092_mode_1296x736_regs),
	},
	{
		.width = 648,
		.height = 368,
		.hts = 1620,
		.vts_def = 740,
		.vts_min = 370,
		.regs = hm1092_mode_648x368_30_regs,
		.regs_len = ARRAY_SIZE(hm1092_mode_648x368_30_regs),
	},
};

static const s64 link_freq_menu_items[] = {
	HM1092_LINK_FREQ_180MHZ,
};

static const char * const hm1092_test_pattern_menu[] = {
	"Disabled",
	"Solid colour",
};

/*
 * INT3472 on this platform exposes a single avdd rail for the IR module; the
 * remaining rails are board-level always-on.
 */
static const char * const hm1092_supply_names[] = {
	"avdd",
};

struct hm1092 {
	struct device *dev;
	struct regmap *regmap;
	struct v4l2_subdev sd;
	struct media_pad pad;
	struct v4l2_ctrl_handler ctrl_handler;

	struct v4l2_ctrl *link_freq;
	struct v4l2_ctrl *pixel_rate;
	struct v4l2_ctrl *vblank;
	struct v4l2_ctrl *hblank;
	struct v4l2_ctrl *exposure;

	const struct hm1092_mode *cur_mode;
	u32 link_freq_index;
	/* Protected by the subdev state lock, which is the control lock. */
	bool streaming;

	struct clk *clk;
	struct gpio_desc *reset;
	struct gpio_desc *powerdown;
	struct regulator_bulk_data supplies[ARRAY_SIZE(hm1092_supply_names)];
};

static inline struct hm1092 *to_hm1092(struct v4l2_subdev *subdev)
{
	return container_of(subdev, struct hm1092, sd);
}

static const struct hm1092_mode *hm1092_find_mode(u32 width, u32 height)
{
	unsigned int i;

	for (i = 0; i < ARRAY_SIZE(supported_modes); i++)
		if (supported_modes[i].width == width &&
		    supported_modes[i].height == height)
			return &supported_modes[i];

	return &supported_modes[0];
}

static int hm1092_set_ctrl(struct v4l2_ctrl *ctrl)
{
	struct hm1092 *hm1092 =
		container_of(ctrl->handler, struct hm1092, ctrl_handler);
	const struct hm1092_mode *mode = hm1092->cur_mode;
	s64 exposure_max;
	int ret;

	if (ctrl->id == V4L2_CID_VBLANK) {
		exposure_max = mode->height + ctrl->val -
			       HM1092_EXPOSURE_MAX_MARGIN;
		__v4l2_ctrl_modify_range(hm1092->exposure,
					 hm1092->exposure->minimum,
					 exposure_max, hm1092->exposure->step,
					 exposure_max);
	}

	if (!pm_runtime_get_if_in_use(hm1092->dev))
		return 0;

	ret = 0;
	switch (ctrl->id) {
	case V4L2_CID_ANALOGUE_GAIN:
		cci_write(hm1092->regmap, HM1092_REG_ANALOG_GAIN, ctrl->val,
			  &ret);
		break;
	case V4L2_CID_DIGITAL_GAIN:
		cci_write(hm1092->regmap, HM1092_REG_DGTL_GAIN_H,
			  (ctrl->val >> 8) & 0xff, &ret);
		cci_write(hm1092->regmap, HM1092_REG_DGTL_GAIN_L,
			  ctrl->val & 0xff, &ret);
		break;
	case V4L2_CID_EXPOSURE:
		cci_write(hm1092->regmap, HM1092_REG_EXPOSURE_H,
			  (ctrl->val >> 8) & 0xff, &ret);
		cci_write(hm1092->regmap, HM1092_REG_EXPOSURE_L,
			  ctrl->val & 0xff, &ret);
		break;
	case V4L2_CID_VBLANK: {
		u32 vts = mode->height + ctrl->val;

		cci_write(hm1092->regmap, HM1092_REG_VTS_H,
			  (vts >> 8) & 0xff, &ret);
		cci_write(hm1092->regmap, HM1092_REG_VTS_L, vts & 0xff, &ret);
		break;
	}
	case V4L2_CID_TEST_PATTERN:
		cci_write(hm1092->regmap, HM1092_REG_TEST_PATTERN,
			  ctrl->val ? HM1092_TEST_PATTERN_ENABLE : 0, &ret);
		break;
	default:
		ret = -EINVAL;
		break;
	}

	if (!ret) {
		/* Latch the shadow registers. */
		cci_write(hm1092->regmap, HM1092_REG_COMMAND_UPDATE, 1, &ret);
		cci_write(hm1092->regmap, HM1092_REG_COMMAND_UPDATE, 0, &ret);
	}

	pm_runtime_put(hm1092->dev);

	return ret;
}

static const struct v4l2_ctrl_ops hm1092_ctrl_ops = {
	.s_ctrl = hm1092_set_ctrl,
};

static int hm1092_init_controls(struct hm1092 *hm1092)
{
	const struct hm1092_mode *mode = hm1092->cur_mode;
	struct v4l2_ctrl_handler *ctrl_hdlr = &hm1092->ctrl_handler;
	struct v4l2_fwnode_device_properties props;
	s64 exposure_max, h_blank, pixel_rate;
	int ret;

	ret = v4l2_fwnode_device_parse(hm1092->dev, &props);
	if (ret)
		return ret;

	ret = v4l2_ctrl_handler_init(ctrl_hdlr, 10);
	if (ret)
		return ret;

	hm1092->link_freq =
		v4l2_ctrl_new_int_menu(ctrl_hdlr, &hm1092_ctrl_ops,
				       V4L2_CID_LINK_FREQ,
				       ARRAY_SIZE(link_freq_menu_items) - 1,
				       hm1092->link_freq_index,
				       link_freq_menu_items);
	if (hm1092->link_freq)
		hm1092->link_freq->flags |= V4L2_CTRL_FLAG_READ_ONLY;

	pixel_rate = div_s64(link_freq_menu_items[hm1092->link_freq_index] *
			     2 * HM1092_DATA_LANES, HM1092_RGB_DEPTH);
	hm1092->pixel_rate =
		v4l2_ctrl_new_std(ctrl_hdlr, &hm1092_ctrl_ops,
				  V4L2_CID_PIXEL_RATE, pixel_rate, pixel_rate,
				  1, pixel_rate);
	if (hm1092->pixel_rate)
		hm1092->pixel_rate->flags |= V4L2_CTRL_FLAG_READ_ONLY;

	hm1092->vblank =
		v4l2_ctrl_new_std(ctrl_hdlr, &hm1092_ctrl_ops, V4L2_CID_VBLANK,
				  mode->vts_min - mode->height,
				  HM1092_VTS_MAX - mode->height, 1,
				  mode->vts_def - mode->height);

	h_blank = mode->hts - mode->width;
	hm1092->hblank = v4l2_ctrl_new_std(ctrl_hdlr, &hm1092_ctrl_ops,
					   V4L2_CID_HBLANK, h_blank, h_blank,
					   1, h_blank);
	if (hm1092->hblank)
		hm1092->hblank->flags |= V4L2_CTRL_FLAG_READ_ONLY;

	v4l2_ctrl_new_std(ctrl_hdlr, &hm1092_ctrl_ops, V4L2_CID_ANALOGUE_GAIN,
			  HM1092_ANAL_GAIN_MIN, HM1092_ANAL_GAIN_MAX,
			  HM1092_ANAL_GAIN_STEP, HM1092_ANAL_GAIN_DEF);
	v4l2_ctrl_new_std(ctrl_hdlr, &hm1092_ctrl_ops, V4L2_CID_DIGITAL_GAIN,
			  HM1092_DGTL_GAIN_MIN, HM1092_DGTL_GAIN_MAX,
			  HM1092_DGTL_GAIN_STEP, HM1092_DGTL_GAIN_DEF);

	exposure_max = mode->vts_def - HM1092_EXPOSURE_MAX_MARGIN;
	hm1092->exposure =
		v4l2_ctrl_new_std(ctrl_hdlr, &hm1092_ctrl_ops,
				  V4L2_CID_EXPOSURE, HM1092_EXPOSURE_MIN,
				  exposure_max, HM1092_EXPOSURE_STEP,
				  min_t(s64, HM1092_EXPOSURE_DEF,
					exposure_max));

	v4l2_ctrl_new_std_menu_items(ctrl_hdlr, &hm1092_ctrl_ops,
				     V4L2_CID_TEST_PATTERN,
				     ARRAY_SIZE(hm1092_test_pattern_menu) - 1,
				     0, 0, hm1092_test_pattern_menu);

	/* Orientation and rotation, as ipu-bridge or the firmware report them. */
	v4l2_ctrl_new_fwnode_properties(ctrl_hdlr, &hm1092_ctrl_ops, &props);

	if (ctrl_hdlr->error) {
		ret = ctrl_hdlr->error;
		v4l2_ctrl_handler_free(ctrl_hdlr);
		return ret;
	}

	hm1092->sd.ctrl_handler = ctrl_hdlr;

	return 0;
}

static void hm1092_fill_format(struct v4l2_mbus_framefmt *fmt,
			       const struct hm1092_mode *mode)
{
	memset(fmt, 0, sizeof(*fmt));
	fmt->width = mode->width;
	fmt->height = mode->height;
	/*
	 * The sensor is monochrome, which would be MEDIA_BUS_FMT_Y10_1X10. The
	 * IPU7 ISYS (staging, Linux 7.3.1) lists Y10 on its CSI-2 subdevice but
	 * has no Y10 pixel format on its capture nodes, so a Y10 stream cannot
	 * be captured end to end; IPU6 has one. The stream is therefore
	 * described as SGRBG10 and consumers treat every "Bayer" sample as a
	 * luma sample. Read from the source, not tried on hardware.
	 */
	fmt->code = MEDIA_BUS_FMT_SGRBG10_1X10;
	fmt->field = V4L2_FIELD_NONE;
	fmt->colorspace = V4L2_COLORSPACE_RAW;
}

/*
 * Both modes read the whole pixel array. The vendor's 648x368 table programs
 * the readout window (0x0344..0x034b) to the full array and halves only the
 * output size (0x034c..0x034f), so it is a 2:1 reduction of the full field of
 * view, not a crop. The window ends at 1293 and 733 there; the array's real
 * edge is not documented, so report the native rectangle.
 */
static void hm1092_fill_crop(struct v4l2_rect *crop)
{
	crop->left = 0;
	crop->top = 0;
	crop->width = HM1092_NATIVE_WIDTH;
	crop->height = HM1092_NATIVE_HEIGHT;
}

static int hm1092_start_streaming(struct hm1092 *hm1092)
{
	const struct hm1092_mode *mode = hm1092->cur_mode;
	int ret;

	ret = cci_write(hm1092->regmap, HM1092_REG_SW_RESET,
			HM1092_SW_RESET, NULL);
	if (ret)
		return ret;
	fsleep(2000);

	ret = regmap_multi_reg_write(hm1092->regmap, hm1092_global_regs,
				     ARRAY_SIZE(hm1092_global_regs));
	if (ret) {
		dev_err(hm1092->dev, "failed to initialise sensor: %d\n", ret);
		return ret;
	}

	ret = regmap_multi_reg_write(hm1092->regmap, mode->regs,
				     mode->regs_len);
	if (ret) {
		dev_err(hm1092->dev, "failed to set mode: %d\n", ret);
		return ret;
	}

	ret = __v4l2_ctrl_handler_setup(hm1092->sd.ctrl_handler);
	if (ret)
		return ret;

	return cci_write(hm1092->regmap, HM1092_REG_MODE_SELECT,
			 HM1092_MODE_STREAMING, NULL);
}

static void hm1092_stop_streaming(struct hm1092 *hm1092)
{
	cci_write(hm1092->regmap, HM1092_REG_MODE_SELECT,
		  HM1092_MODE_STANDBY, NULL);
}

static int hm1092_set_stream(struct v4l2_subdev *sd, int enable)
{
	struct hm1092 *hm1092 = to_hm1092(sd);
	struct v4l2_subdev_state *state;
	int ret = 0;

	state = v4l2_subdev_lock_and_get_active_state(sd);

	if (enable) {
		ret = pm_runtime_resume_and_get(hm1092->dev);
		if (ret < 0)
			goto unlock;

		ret = hm1092_start_streaming(hm1092);
		if (ret) {
			pm_runtime_put(hm1092->dev);
			goto unlock;
		}
		hm1092->streaming = true;
	} else {
		hm1092_stop_streaming(hm1092);
		hm1092->streaming = false;
		pm_runtime_put(hm1092->dev);
	}

unlock:
	v4l2_subdev_unlock_state(state);

	return ret;
}

static int hm1092_set_format(struct v4l2_subdev *sd,
			     struct v4l2_subdev_state *state,
			     struct v4l2_subdev_format *fmt)
{
	struct hm1092 *hm1092 = to_hm1092(sd);
	const struct hm1092_mode *mode;
	struct v4l2_mbus_framefmt *format;
	s64 exposure_max, h_blank;

	/* The mode registers are written at stream-on; do not change them now. */
	if (fmt->which == V4L2_SUBDEV_FORMAT_ACTIVE && hm1092->streaming)
		return -EBUSY;

	mode = hm1092_find_mode(fmt->format.width, fmt->format.height);

	format = v4l2_subdev_state_get_format(state, 0);
	hm1092_fill_format(format, mode);
	fmt->format = *format;

	hm1092_fill_crop(v4l2_subdev_state_get_crop(state, 0));

	if (fmt->which == V4L2_SUBDEV_FORMAT_TRY)
		return 0;

	hm1092->cur_mode = mode;

	__v4l2_ctrl_modify_range(hm1092->vblank, mode->vts_min - mode->height,
				 HM1092_VTS_MAX - mode->height, 1,
				 mode->vts_def - mode->height);
	__v4l2_ctrl_s_ctrl(hm1092->vblank, mode->vts_def - mode->height);

	h_blank = mode->hts - mode->width;
	__v4l2_ctrl_modify_range(hm1092->hblank, h_blank, h_blank, 1, h_blank);

	exposure_max = mode->vts_def - HM1092_EXPOSURE_MAX_MARGIN;
	__v4l2_ctrl_modify_range(hm1092->exposure, hm1092->exposure->minimum,
				 exposure_max, hm1092->exposure->step,
				 min_t(s64, HM1092_EXPOSURE_DEF, exposure_max));

	return 0;
}

static int hm1092_init_state(struct v4l2_subdev *sd,
			     struct v4l2_subdev_state *state)
{
	struct v4l2_mbus_framefmt *format =
		v4l2_subdev_state_get_format(state, 0);

	hm1092_fill_format(format, &supported_modes[0]);
	hm1092_fill_crop(v4l2_subdev_state_get_crop(state, 0));

	return 0;
}

static int hm1092_enum_mbus_code(struct v4l2_subdev *sd,
				 struct v4l2_subdev_state *state,
				 struct v4l2_subdev_mbus_code_enum *code)
{
	if (code->index > 0)
		return -EINVAL;

	code->code = MEDIA_BUS_FMT_SGRBG10_1X10;

	return 0;
}

static int hm1092_enum_frame_size(struct v4l2_subdev *sd,
				  struct v4l2_subdev_state *state,
				  struct v4l2_subdev_frame_size_enum *fse)
{
	if (fse->index >= ARRAY_SIZE(supported_modes))
		return -EINVAL;

	if (fse->code != MEDIA_BUS_FMT_SGRBG10_1X10)
		return -EINVAL;

	fse->min_width = supported_modes[fse->index].width;
	fse->max_width = fse->min_width;
	fse->min_height = supported_modes[fse->index].height;
	fse->max_height = fse->min_height;

	return 0;
}

static int hm1092_get_selection(struct v4l2_subdev *sd,
				struct v4l2_subdev_state *state,
				struct v4l2_subdev_selection *sel)
{
	if (sel->pad != 0)
		return -EINVAL;

	switch (sel->target) {
	case V4L2_SEL_TGT_CROP:
		sel->r = *v4l2_subdev_state_get_crop(state, 0);
		return 0;
	case V4L2_SEL_TGT_NATIVE_SIZE:
	case V4L2_SEL_TGT_CROP_BOUNDS:
	case V4L2_SEL_TGT_CROP_DEFAULT:
		sel->r.left = 0;
		sel->r.top = 0;
		sel->r.width = HM1092_NATIVE_WIDTH;
		sel->r.height = HM1092_NATIVE_HEIGHT;
		return 0;
	}

	return -EINVAL;
}

static const struct v4l2_subdev_video_ops hm1092_video_ops = {
	.s_stream = hm1092_set_stream,
};

static const struct v4l2_subdev_pad_ops hm1092_pad_ops = {
	.set_fmt = hm1092_set_format,
	.get_fmt = v4l2_subdev_get_fmt,
	.get_selection = hm1092_get_selection,
	.enum_mbus_code = hm1092_enum_mbus_code,
	.enum_frame_size = hm1092_enum_frame_size,
};

static const struct v4l2_subdev_ops hm1092_subdev_ops = {
	.video = &hm1092_video_ops,
	.pad = &hm1092_pad_ops,
};

static const struct v4l2_subdev_internal_ops hm1092_internal_ops = {
	.init_state = hm1092_init_state,
};

static const struct media_entity_operations hm1092_subdev_entity_ops = {
	.link_validate = v4l2_subdev_link_validate,
};

static int hm1092_get_pm_resources(struct hm1092 *hm1092)
{
	unsigned long freq;
	int i, ret;

	hm1092->clk = devm_v4l2_sensor_clk_get(hm1092->dev, NULL);
	if (IS_ERR(hm1092->clk))
		return dev_err_probe(hm1092->dev, PTR_ERR(hm1092->clk),
				     "getting clock\n");

	freq = clk_get_rate(hm1092->clk);
	if (freq && freq != HM1092_MCLK)
		dev_warn(hm1092->dev, "unexpected external clock %lu\n", freq);

	hm1092->reset = devm_gpiod_get_optional(hm1092->dev, "reset",
						GPIOD_OUT_HIGH);
	if (IS_ERR(hm1092->reset))
		return dev_err_probe(hm1092->dev, PTR_ERR(hm1092->reset),
				     "getting reset gpio\n");

	hm1092->powerdown = devm_gpiod_get_optional(hm1092->dev, "powerdown",
						    GPIOD_OUT_HIGH);
	if (IS_ERR(hm1092->powerdown))
		return dev_err_probe(hm1092->dev, PTR_ERR(hm1092->powerdown),
				     "getting powerdown gpio\n");

	for (i = 0; i < ARRAY_SIZE(hm1092_supply_names); i++)
		hm1092->supplies[i].supply = hm1092_supply_names[i];

	ret = devm_regulator_bulk_get(hm1092->dev,
				      ARRAY_SIZE(hm1092_supply_names),
				      hm1092->supplies);
	if (ret)
		return dev_err_probe(hm1092->dev, ret, "getting regulators\n");

	return 0;
}

static int hm1092_power_on(struct device *dev)
{
	struct v4l2_subdev *sd = dev_get_drvdata(dev);
	struct hm1092 *hm1092 = to_hm1092(sd);
	int ret;

	ret = clk_prepare_enable(hm1092->clk);
	if (ret) {
		dev_err(dev, "error enabling clk: %d\n", ret);
		return ret;
	}

	ret = regulator_bulk_enable(ARRAY_SIZE(hm1092_supply_names),
				    hm1092->supplies);
	if (ret) {
		dev_err(dev, "error enabling regulators: %d\n", ret);
		clk_disable_unprepare(hm1092->clk);
		return ret;
	}

	if (hm1092->reset || hm1092->powerdown) {
		fsleep(2000);
		gpiod_set_value_cansleep(hm1092->powerdown, 0);
		gpiod_set_value_cansleep(hm1092->reset, 0);
	}

	/* Himax parts need the supplies stable before the first i2c access. */
	fsleep(20000);

	return 0;
}

static int hm1092_power_off(struct device *dev)
{
	struct v4l2_subdev *sd = dev_get_drvdata(dev);
	struct hm1092 *hm1092 = to_hm1092(sd);

	gpiod_set_value_cansleep(hm1092->reset, 1);
	gpiod_set_value_cansleep(hm1092->powerdown, 1);

	regulator_bulk_disable(ARRAY_SIZE(hm1092_supply_names),
			       hm1092->supplies);

	clk_disable_unprepare(hm1092->clk);

	return 0;
}

static int hm1092_identify_module(struct hm1092 *hm1092)
{
	u64 hi, lo, val;
	int ret = 0;

	cci_read(hm1092->regmap, HM1092_REG_CHIP_ID_H, &hi, &ret);
	cci_read(hm1092->regmap, HM1092_REG_CHIP_ID_L, &lo, &ret);
	if (ret)
		return dev_err_probe(hm1092->dev, ret, "reading chip id\n");

	val = (hi << 8) | lo;

	if (val != HM1092_CHIP_ID && val != HM1092_CHIP_ID_ALT) {
		dev_err(hm1092->dev, "chip id mismatch: got 0x%llx\n", val);
		return -ENXIO;
	}

	dev_dbg(hm1092->dev, "Himax HM1092 detected, chip id 0x%llx\n", val);

	return 0;
}

static int hm1092_check_hwcfg(struct hm1092 *hm1092)
{
	struct v4l2_fwnode_endpoint bus_cfg = {
		.bus_type = V4L2_MBUS_CSI2_DPHY
	};
	struct fwnode_handle *ep, *fwnode = dev_fwnode(hm1092->dev);
	unsigned long link_freq_bitmap;
	int ret;

	/* The fwnode graph is built by ipu-bridge; wait for it. */
	ep = fwnode_graph_get_endpoint_by_id(fwnode, 0, 0, 0);
	if (!ep)
		return dev_err_probe(hm1092->dev, -EPROBE_DEFER,
				     "waiting for fwnode graph endpoint\n");

	ret = v4l2_fwnode_endpoint_alloc_parse(ep, &bus_cfg);
	fwnode_handle_put(ep);
	if (ret)
		return dev_err_probe(hm1092->dev, ret, "parsing endpoint\n");

	ret = v4l2_link_freq_to_bitmap(hm1092->dev, bus_cfg.link_frequencies,
				       bus_cfg.nr_of_link_frequencies,
				       link_freq_menu_items,
				       ARRAY_SIZE(link_freq_menu_items),
				       &link_freq_bitmap);
	if (ret)
		goto out;

	hm1092->link_freq_index = ffs(link_freq_bitmap) - 1;

	if (bus_cfg.bus.mipi_csi2.num_data_lanes != HM1092_DATA_LANES) {
		ret = dev_err_probe(hm1092->dev, -EINVAL,
				    "number of CSI2 data lanes %u is not supported\n",
				    bus_cfg.bus.mipi_csi2.num_data_lanes);
		goto out;
	}

out:
	v4l2_fwnode_endpoint_free(&bus_cfg);
	return ret;
}

static void hm1092_remove(struct i2c_client *client)
{
	struct v4l2_subdev *sd = i2c_get_clientdata(client);

	v4l2_async_unregister_subdev(sd);
	v4l2_subdev_cleanup(sd);
	media_entity_cleanup(&sd->entity);
	v4l2_ctrl_handler_free(sd->ctrl_handler);

	pm_runtime_disable(&client->dev);
	if (!pm_runtime_status_suspended(&client->dev)) {
		hm1092_power_off(&client->dev);
		pm_runtime_set_suspended(&client->dev);
	}
}

static int hm1092_probe(struct i2c_client *client)
{
	struct hm1092 *hm1092;
	int ret;

	hm1092 = devm_kzalloc(&client->dev, sizeof(*hm1092), GFP_KERNEL);
	if (!hm1092)
		return -ENOMEM;

	hm1092->dev = &client->dev;
	hm1092->cur_mode = &supported_modes[0];

	hm1092->regmap = devm_cci_regmap_init_i2c(client, 16);
	if (IS_ERR(hm1092->regmap))
		return PTR_ERR(hm1092->regmap);

	v4l2_i2c_subdev_init(&hm1092->sd, client, &hm1092_subdev_ops);
	hm1092->sd.internal_ops = &hm1092_internal_ops;

	ret = hm1092_check_hwcfg(hm1092);
	if (ret)
		return ret;

	ret = hm1092_get_pm_resources(hm1092);
	if (ret)
		return ret;

	ret = hm1092_power_on(&client->dev);
	if (ret)
		return ret;

	ret = hm1092_identify_module(hm1092);
	if (ret)
		goto err_power_off;

	ret = hm1092_init_controls(hm1092);
	if (ret)
		goto err_power_off;

	hm1092->sd.state_lock = hm1092->ctrl_handler.lock;
	hm1092->sd.flags |= V4L2_SUBDEV_FL_HAS_DEVNODE;
	hm1092->sd.entity.ops = &hm1092_subdev_entity_ops;
	hm1092->sd.entity.function = MEDIA_ENT_F_CAM_SENSOR;
	hm1092->pad.flags = MEDIA_PAD_FL_SOURCE;

	ret = media_entity_pads_init(&hm1092->sd.entity, 1, &hm1092->pad);
	if (ret)
		goto err_handler_free;

	ret = v4l2_subdev_init_finalize(&hm1092->sd);
	if (ret)
		goto err_media_entity_cleanup;

	pm_runtime_set_active(&client->dev);
	pm_runtime_enable(&client->dev);
	pm_runtime_idle(&client->dev);

	ret = v4l2_async_register_subdev_sensor(&hm1092->sd);
	if (ret)
		goto err_pm_disable;

	return 0;

err_pm_disable:
	pm_runtime_disable(&client->dev);
	pm_runtime_set_suspended(&client->dev);
	v4l2_subdev_cleanup(&hm1092->sd);

err_media_entity_cleanup:
	media_entity_cleanup(&hm1092->sd.entity);

err_handler_free:
	v4l2_ctrl_handler_free(hm1092->sd.ctrl_handler);

err_power_off:
	hm1092_power_off(&client->dev);

	return ret;
}

static DEFINE_RUNTIME_DEV_PM_OPS(hm1092_pm_ops, hm1092_power_off,
				 hm1092_power_on, NULL);

#ifdef CONFIG_ACPI
static const struct acpi_device_id hm1092_acpi_ids[] = {
	{ "HM1092" },
	{ "HIMX1092" },
	{ }
};
MODULE_DEVICE_TABLE(acpi, hm1092_acpi_ids);
#endif

static struct i2c_driver hm1092_i2c_driver = {
	.driver = {
		.name = "hm1092",
		.pm = pm_ptr(&hm1092_pm_ops),
		.acpi_match_table = ACPI_PTR(hm1092_acpi_ids),
	},
	.probe = hm1092_probe,
	.remove = hm1092_remove,
};
module_i2c_driver(hm1092_i2c_driver);

MODULE_AUTHOR("Alexander Schrab <alexander.schrab@gmail.com>");
MODULE_DESCRIPTION("Himax HM1092 mono/NIR sensor driver");
MODULE_LICENSE("GPL");
