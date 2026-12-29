# Changelog

## 3.2.0
- Menghapus runtime/, deployment-bundle.sh, dan script internal terpisah.
- Menyatukan entrypoint dan fungsi deployment ke deploy.sh.
- Mempertahankan nilai konfigurasi service dari 3.1.1.
- Memisahkan alur Docker dan Kubernetes.
- Mendukung pemilihan satu/semua service enabled.
- Menyediakan generic file/directory mounts dan opsi PVC per mount.
- Menambahkan export/import offline bundle dengan pilihan target platform.
- Menambahkan uninstall service dan konfirmasi penghapusan data.

- Import offline sekarang berlanjut otomatis ke deploy/run pada platform yang dipilih dan menunggu status rollout Kubernetes.

## 3.2.2
- Bootstrap mount Docker: file/folder default disalin dari image ke host saat source belum ada/kosong; file yang sudah ada tidak ditimpa.

## 3.2.3
- Kubernetes file PV now mounts the parent directory and uses subPath for the file.
- Added generic init-container bootstrap for PVC-backed file and directory mounts; existing data is preserved.
- Added non-PVC hostPath file mounting with parent directory + subPath.
