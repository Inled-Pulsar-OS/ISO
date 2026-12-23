# Pasos de la construcción de la ISO  

Explicados para que puedas crear tu propia distribución a partir de este script.  

---
## Fase 0  
Comprueba que tengas instaladas las dependencias. Según estés construyendo el sistema basado en Debian o en Arch necesitarás unas u otras.  

## Fase 1  
Descarga una imagen limpia de Arch o Debian y la deja en conserva, para luego poder copiarla rapidamente en las proximas construccione spara empezar desde una base limpia.

## Fase 2  
Crea la base necesaria tanto en Arch como en Debian para comenzar a construir los paquetes.

## Fase 3  
Clona la base limpia al rootfs para empezar a personalizar a partir de la base limpia, nunca una cosa encima de otra.

## Fase 4  
Monta los sistemas de archivos necesarios y configura el acceso a internet,para poder bajar archivos de internet (repo Inled o paquetes de terceros) 

## Fase 5  
Configura los repositorios de Inled, instala los paquetes necesarios de la distribución (pulsaros-recovery, etc...), hace la configuración para autokey y procede a preparar el instalador nativo Pulsar OS Recovery. Aquí se instalan tanto los paquetes de /PKG subidos al repo de Inled como otros paquetes de Inled.

## Fase 5.5  
Instala las aplicaciones externas, configura flatpak e instala hidamari por Flatpak.  
Asimismo configura el OS release y el autologin para el usuario live

## Fase 6  
Crea el sistema de archivos de ram (init ram fs) de arranque con mkinitcpio, crea logos transparentes para Arch y Debian, añade el menu entry de GRUB, parchea el copytoram de archlinux para que vaya mostrando el progreso...

## Fase 7  
Empaqueta la ISO: coppia el kernel y el initrd, desmonta el rootfs y lo comprime en un squashfs, que es basicamente un reducto de todo el sistema de archivos, en reduccion Pedro Ximenez :)
Mete el kernel y el initrd al iso staging, configura los parametros de arranque para cada entry e instala los iconos y empaqueta tanto la grub como el refind previamente configurados.

## El entorno Live del instalador es el Recovery Debian  
Cuando existen `recovery/filesystem.squashfs`, `vmlinuz-recovery` e `initramfs-recovery.img` en el staging, `build-iso.sh` activa el *Lightweight Live Mode* (busca esa línea en el log): descarta el squashfs de escritorio de ~2,5 GB y la ISO arranca el **Recovery Debian** como entorno Live. El sistema real viaja aparte, en `rootfs.btrfs.zst`.

Consecuencias:
- **El instalador (`pulsaros-recovery/usr/share/pulsaros-recovery/recovery.py`) se ejecuta dentro del Recovery Debian**, no en el rootfs de Arch/Debian que se instala. Las herramientas que usa (`sgdisk`, `parted`, `wipefs`, `mkfs.btrfs`, `mkfs.vfat`, `cryptsetup`, `rsync`, `zstd`, `unsquashfs`...) tienen que estar en `configs/recovery-debian.list`. Añadirlas a `base-arch*.list` o `base*.list` **no** las pone en el Live.
- `build-recovery-image.sh` construye ese Recovery sobre una base Debian en caché (`build/base-recovery`). Los paquetes nuevos de `recovery-debian.list` se instalan en la caché sin necesidad de limpiarla.
- El script aborta si falta alguna herramienta imprescindible del instalador. Si el error de una ISO es `No such file or directory: '<herramienta>'` durante la instalación, el sitio donde añadirla es `recovery-debian.list` (nombre Debian del paquete: `gdisk`, no `gptfdisk`).
- Las listas `base-*.list` siguen definiendo el sistema que se instala (el contenido de `rootfs.btrfs.zst`).

---
Y con esto ya tendríamos una ISO usable de Pulsar OS.
