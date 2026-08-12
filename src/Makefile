# Out-of-tree build for the Himax HM1092 sensor driver.
#
#   make                       build against the running kernel
#   make KDIR=/path/to/build   build against a specific kernel
#   sudo make install          install into updates/ and run depmod

obj-m += hm1092.o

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
