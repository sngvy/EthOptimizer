# EthOptimizer

## Описание

Оптимизация параметров сетевых интерфейсов с учётом драйвера, оборудования и ресурсов CPU. Поддерживает автоматический выбор интерфейса и применение настроек при загрузке.

Поддерживаемые системы: Linux; root, systemd, iproute2, ethtool.

## Установка

```bash
sudo bash -c 's=$(curl -fsSL https://raw.githubusercontent.com/sngvy/EthOptimizer/main/EthOptimizer.sh) && [[ -n $s ]] && bash <(printf "%s\n" "$s")'
```

Дополнительные параметры запуска:

- `--interface IFACE` — выбрать интерфейс вручную.
- `--systemd` — настроить автозапуск.
- `--no-systemd` — не создавать новую службу и не менять состояние существующей.
- `-h` / `--help` — справка.

## Настройка

- **Автозапуск:** при первой установке выбрать, создавать ли службу systemd для применения оптимизаций при загрузке.

## Удаление

```bash
sudo bash -c 's=$(curl -fsSL https://raw.githubusercontent.com/sngvy/EthOptimizer/main/EthOptimizer.sh) && [[ -n $s ]] && bash <(printf "%s\n" "$s") --uninstall'
```

Удаляются собственные файлы и автозапуск. Применённые параметры интерфейса не сбрасываются на лету; для их сброса запланируйте перезагрузку. Общее udev-правило сохраняется, пока установлен TCPOptimizer.

## Файлы и службы

| Путь | Назначение |
|---|---|
| `/usr/local/bin/eth-optimizer.sh` | Применение сетевых оптимизаций |
| `/etc/systemd/system/eth-optimizer.service` | Конфигурация автозапуска |
| `/etc/udev/rules.d/99-network-txqueuelen.rules` | Общее с TCPOptimizer правило для txqueuelen |

| Служба | Назначение |
|---|---|
| `eth-optimizer.service` | Применение настроек при загрузке (опционально) |

## Диагностика

```bash
# Сетевые интерфейсы
ip link show

# Состояние службы автозапуска
systemctl status eth-optimizer.service

# Параметры offload интерфейса eth0 (замените на свой)
sudo ethtool -k eth0

# Длина очереди передачи и сохранённое правило
cat /sys/class/net/eth0/tx_queue_len
cat /etc/udev/rules.d/99-network-txqueuelen.rules
```
