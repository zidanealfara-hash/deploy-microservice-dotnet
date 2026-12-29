# Universal Deployment v3.2.0

Paket deployment Docker **atau** Kubernetes (RKE2) dengan satu file konfigurasi:
`config/deployment.json`.

## Menjalankan

```bash
chmod +x deploy.sh
./deploy.sh
```

Menu menyediakan deploy/uninstall per service atau semua service enabled, export/import offline bundle, dan status.
Pilihan platform bersifat eksklusif: menu Docker hanya menjalankan perintah Docker; menu Kubernetes hanya menjalankan `kubectl`.
Import offline meminta target Docker atau Kubernetes (RKE2/containerd), lalu otomatis menjalankan workload pada platform yang dipilih.

## Persyaratan

- Rocky Linux dengan Bash, Python 3, Git.
- Docker Engine untuk target Docker.
- `kubectl` yang terhubung ke cluster RKE2 untuk target Kubernetes.
- Untuk import image ke RKE2: `ctr` dengan akses ke containerd RKE2. Sesuaikan socket/context CLI bila host menggunakan konfigurasi non-default.

## Konfigurasi

Semua konfigurasi service, port, repository, branch, image, mount, dan PVC ada di `config/deployment.json`.
Mount berada pada `services.<service>.mounts[]` dan mendukung `type: file` atau `type: directory`, `source`, `target`, `read_only`, serta opsi `kubernetes` (`pvc`, `capacity`, `access_modes`, `storage_class`, `reclaim_policy`).

Path `source` relatif terhadap root paket, kecuali diawali `/`.
Untuk mount Kubernetes dengan `pvc: true`, PV hostPath menunjuk ke path source tersebut. Ini sesuai untuk cluster single-node atau node-local storage; bukan storage bersama multi-node.

## Catatan penting

- File konfigurasi existing disalin tanpa mengubah nilai service.
- Uninstall menghapus workload/container dan image terkait; penghapusan data pada `volumes/` memerlukan konfirmasi terpisah.
- Network Docker hanya dihapus bila tidak ada container yang masih menggunakannya.
- PV/PVC dihapus hanya untuk mount yang didefinisikan pada service terpilih.
- Sebelum production, review `deployment.json`, kredensial, kebijakan storage, dan jalankan pengujian pada environment staging. Paket ini tidak dapat menguji koneksi ke host/cluster Anda.

## Bootstrap konfigurasi mount

Pada deployment Docker pertama, bila `mounts[].source` belum ada (file) atau masih kosong (directory), deploy.sh mencoba menyalin isi default dari `mounts[].target` di image ke host sebelum menjalankan container. Pastikan path `target` memang ada di image. Setelah file/folder tersedia di `volumes/`, file tersebut menjadi sumber bind mount dan dapat diedit dari host. File yang sudah ada tidak ditimpa.

## Kubernetes mount bootstrap (v3.2.3)

Untuk mount PVC bertipe `file`, PersistentVolume menunjuk ke folder induk di host dan Pod memakai `subPath` berupa nama file. Init container memakai image aplikasi yang sama untuk menyalin file default dari image ke PVC bila file belum ada. Untuk mount `directory`, isi default disalin hanya ketika PVC masih kosong. File/folder yang sudah berisi data tidak ditimpa. Mekanisme ini memerlukan image aplikasi memiliki `/bin/sh`, `cp`, dan `ls` (umum pada image ASP.NET Linux). Untuk image distroless, sediakan init image khusus yang memiliki utilitas tersebut.
