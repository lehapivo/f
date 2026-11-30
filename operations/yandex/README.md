# Развёртывание сервиса клиентов в личном Yandex Cloud

Используйте отдельный каталог для учебного проекта. Сервис клиентов запускается в Serverless Containers, образ хранится в Container Registry. PostgreSQL и RabbitMQ должны быть доступны из облака. Адреса контейнеров из локального Docker Compose работают только на локальном стенде.

## Реестр и сервисные аккаунты

Войдите в [консоль Yandex Cloud](https://console.yandex.cloud/), выберите каталог проекта и скопируйте его ID. Запустите скрипт из [Cloud Shell](https://yandex.cloud/ru/docs/console/quickstart/cloud-shell) или из Bash, где авторизован `yc` и установлены `jq` и [GitHub CLI](https://cli.github.com/). Скрипт работает с репозиторием `lehapivo/f`.

После сохранения скрипта в текущую папку выполните:

```bash
bash bootstrap.sh ID_КАТАЛОГА
```

Если PostgreSQL и RabbitMQ находятся в частной сети Yandex Cloud, вторым аргументом передайте ID этой сети. Ввод строк подключения скрыт. Пока адреса не готовы, пропустите оба поля. Скрипт создаст или найдёт реестр `autoservice-pr9` и аккаунты `autoservice-pr9-deploy` и `autoservice-pr9-runtime`, назначит роли и запишет параметры в GitHub Secrets. При каждом запуске скрипт генерирует новый авторизованный ключ для аккаунта CI.

| Секрет | Значение |
|---|---|
| `YC_KEYS` | Авторизованный JSON-ключ аккаунта CI |
| `YC_FOLDER_ID` | ID каталога личного Yandex Cloud |
| `YC_REGISTRY_ID` | ID реестра Container Registry |
| `YC_CONTAINER_NAME` | `sedov-autoservice-clients` |
| `YC_SA_ID` | ID аккаунта, от имени которого ревизия читает образ |
| `ENV_POSTGRES_URL` | Строка подключения PostgreSQL с именем базы данных |
| `ENV_AMQP_URL` | Строка подключения RabbitMQ с виртуальным хостом, если его требует сервер |

## PostgreSQL и RabbitMQ на отдельном Ubuntu VPS

Для VPS с уже работающим Docker установщик создаёт контейнеры `autoservice-pr9-postgres` и `autoservice-pr9-rabbitmq`. Для запуска нужен публичный IPv4, свободные TCP-порты 80, 55432 и 15671 и внешняя доступность порта 80 для выпуска и обновления сертификата Let’s Encrypt. Установщик использует существующий Docker и не меняет его настройки или конфигурацию VPN.

Сохраните `vps.sh` из этого каталога. В консоли VPS под `root` выполните:

```bash
bash vps.sh install 'ПУБЛИЧНЫЙ_IPv4' 'ВАША_ПОЧТА'
```

Установщик создаёт отдельные тома для данных, генерирует пароли и проверяет TLS на обоих сервисах. Таймер `autoservice-pr9-tls.timer` проверяет срок действия сертификата дважды в сутки. Для проверки контейнеров можно вывести их статус командой `docker ps --filter name=autoservice-pr9`.

После успешного запуска перенесите строки подключения с VPS в GitHub Actions secrets. Если на VPS доступен CLI `gh`, выполните `bash /opt/autoservice-pr9-vps/manage.sh github`. Если вы добавляете секреты через интерфейс GitHub, используйте файлы `/opt/autoservice-pr9-vps/postgres-url` для `ENV_POSTGRES_URL` и `/opt/autoservice-pr9-vps/amqp-url` для `ENV_AMQP_URL`. В файлах содержатся пароли.

## Запуск и проверка

После настройки обеих зависимостей создайте переменную репозитория `AUTOSERVICE_DEPLOY_YC=true`. При частной сети также нужна переменная `YC_NETWORK_ID` с ID сети. Запуск по push в ветку `autoservice-pr9-10` проверит настройки, прогонит тесты, загрузит образ сервиса клиентов в реестр и создаст приватную серверную ревизию.

В разделе Actions найдите работу **Check Yandex Cloud settings**. Она выводит имена отсутствующих параметров. Работа **deploy-clients** передаёт краткоживущий IAM-токен при вызове приватного адреса и проверяет ответы `GET /health` и `GET /api/clients/00000000-0000-0000-0000-000000000000`. Второй запрос читает PostgreSQL и ожидает доменную ошибку `client_not_found`.
