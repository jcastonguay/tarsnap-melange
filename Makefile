# Build a melange APK package for tarsnap and apko container images from it.
#
#   make                    build the package and image for $(ARCH) (x86_64)
#   make ARCH=aarch64 ...   same, for arm64 (compiles under QEMU; see note below)
#   make package            build only the APK package
#   make test               run the melange test pipeline against the package
#   make image              build only the container image tarball
#   make load               load the image into the local podman/docker store
#   make verify             load, then run ./verify.sh against the image
#   make manifest           merge the built images into one multi-arch image
#   make all-arches         build x86_64 and aarch64, then merge them
#   make clean              remove build outputs
#
# Override the toolchain if melange/apko are not on PATH:
#   make MELANGE=/path/to/melange APKO=/path/to/apko ARCH=aarch64
#
# Cross-arch note: melange has to actually *run* the toolchain to compile, so a
# non-native arch needs QEMU user-mode emulation. This host already has
# /proc/sys/fs/binfmt_misc/qemu-aarch64 registered, so binfmt_misc dispatches
# the aarch64 binaries automatically and no --runner flag is needed. On a host
# without it, install qemu-user-static, or pass MELANGE_EXTRA=--runner qemu.

MELANGE ?= melange
APKO   ?= apko
ARCH   ?= x86_64

CONFIG       := tarsnap.yaml
APKO_CONFIG  := apko.yaml
SIGNING_KEY  := signing-key.rsa
IMAGE_TAR    := tarsnap-container-$(ARCH).tar
IMAGE_TAG    := tarsnap:local
MULTI_TAG    := $(IMAGE_TAG)-multi
ALL_ARCHES   := x86_64 aarch64

# melange/apko name architectures one way (aarch64), podman reports them another
# (arm64) when it loads an image. Map between the two.
oci_arch = $(if $(filter aarch64,$(1)),arm64,$(if $(filter x86_64,$(1)),amd64,$(1)))
LOADED_TAG := $(IMAGE_TAG)-$(call oci_arch,$(ARCH))
LOADED_TAGS := $(foreach a,$(ALL_ARCHES),$(IMAGE_TAG)-$(call oci_arch,$(a)))

.PHONY: all package test image load verify manifest all-arches clean

all: package image

$(SIGNING_KEY):
	$(MELANGE) keygen $(SIGNING_KEY)

# The package must be signed for apko to install it from the local repository,
# so `package` always depends on the key existing.
package: $(SIGNING_KEY)
	$(MELANGE) build --arch $(ARCH) --signing-key $(SIGNING_KEY) $(CONFIG)

test: package
	# -r takes the *parent* of the per-arch directory; melange appends $(ARCH).
	# -k supplies the public key for that local repository, which melange cannot
	# discover on its own the way it does for a remote one.
	$(MELANGE) test --arch $(ARCH) -r packages -k $(SIGNING_KEY).pub $(CONFIG)

# apko does not truncate an existing output file: rebuild a *smaller* image over
# the old tarball and the stale bytes stay behind past the tar EOF marker, so
# `ls` keeps reporting the old size and the file carries ~500 KB of garbage.
# Remove it first so the tarball on disk is exactly what apko wrote.
image: package
	rm -f $(IMAGE_TAR)
	$(APKO) build $(APKO_CONFIG) $(IMAGE_TAG) $(IMAGE_TAR) --arch $(ARCH)

load: image
	podman load -i $(IMAGE_TAR)

verify: load
	./verify.sh $(LOADED_TAG)

# Merge the per-arch images into one multi-arch image, so pulling a single tag
# selects the right architecture automatically.
manifest:
	@for t in $(LOADED_TAGS); do \
	  podman image exists $$t || { echo "no image for $$t -- run 'make load ARCH=<arch>' first"; exit 1; }; \
	done
	@podman manifest rm $(MULTI_TAG) >/dev/null 2>&1 || true
	podman manifest create $(MULTI_TAG) >/dev/null
	@for t in $(LOADED_TAGS); do \
	  echo "  adding $$t"; podman manifest add $(MULTI_TAG) $$t >/dev/null || exit 1; \
	done
	@echo "$(MULTI_TAG) contents:"
	@podman manifest inspect $(MULTI_TAG) | grep -E '"architecture"|"os"' | sed 's/^/  /'

all-arches:
	@for a in $(ALL_ARCHES); do $(MAKE) load ARCH=$$a || exit 1; done
	@$(MAKE) manifest

clean:
	rm -rf packages melange-cache tarsnap-container-*.tar sbom-*.spdx.json