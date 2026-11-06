# SPDX-License-Identifier: GPL-2.0-only
#
# Out-of-tree build for the Himax HM1092 sensor driver.
#
#   make                       build against the running kernel
#   make KDIR=/path/to/build   build against a specific kernel
#   sudo make install          install into updates/ and run depmod
#
# Needs Linux 6.18 or newer, see the check below.

ifneq ($(KERNELRELEASE),)
# kbuild pass: VERSION and PATCHLEVEL come from the kernel's top Makefile.
ifneq ($(shell test $(VERSION) -lt 6 -o \( $(VERSION) -eq 6 -a $(PATCHLEVEL) -lt 18 \) && echo old),)
$(error hm1092 needs Linux 6.18 or newer (devm_v4l2_sensor_clk_get()), this is $(VERSION).$(PATCHLEVEL))
endif

obj-m += hm1092.o

else

KDIR ?= /lib/modules/$(shell uname -r)/build
KVER ?= $(shell basename $(shell readlink -f $(KDIR)/../) 2>/dev/null || uname -r)
PWD  := $(shell pwd)

all modules:
	$(MAKE) -C $(KDIR) M=$(PWD) modules

clean:
	$(MAKE) -C $(KDIR) M=$(PWD) clean

install: modules
	$(MAKE) -C $(KDIR) M=$(PWD) INSTALL_MOD_PATH=$(INSTALL_MOD_PATH) \
		INSTALL_MOD_DIR=updates modules_install
	depmod -a $(KVER)

.PHONY: all modules clean install

endif
