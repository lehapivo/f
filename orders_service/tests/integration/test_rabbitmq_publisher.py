"""ПР8, доп. задание: публикация события в настоящий RabbitMQ."""
import json
import os
from uuid import uuid4

import pika
import pytest

from app.messaging import RabbitPublisher
from app.settings import settings

pytestmark = pytest.mark.integration


def test_order_created_reaches_bound_queue(monkeypatch):
    url = os.getenv("TEST_AMQP_URL")
    if not url:
        pytest.skip("TEST_AMQP_URL is not set")
    exchange = f"autoservice_test_{uuid4().hex[:6]}"      # отдельный обменник, чтобы не задеть сервисы
    monkeypatch.setattr(settings, "amqp_url", url)
    monkeypatch.setattr(settings, "exchange", exchange)

    connection = pika.BlockingConnection(pika.URLParameters(url))
    channel = connection.channel()
    channel.exchange_declare(exchange=exchange, exchange_type="topic", durable=True)
    queue = channel.queue_declare(queue="", exclusive=True).method.queue
    channel.queue_bind(exchange=exchange, queue=queue, routing_key="order.created")
    try:
        order_id = uuid4()
        RabbitPublisher().publish("order.created", {"order_id": order_id, "complaint": "Шум"})
        RabbitPublisher().publish("order.closed", {"order_id": order_id})   # не должно попасть в очередь

        method, properties, body = channel.basic_get(queue=queue, auto_ack=True)
        assert method.routing_key == "order.created"
        assert properties.delivery_mode == 2                                 # persistent
        assert json.loads(body) == {"order_id": str(order_id), "complaint": "Шум"}
        assert channel.basic_get(queue=queue, auto_ack=True)[0] is None     # order.closed отфильтрован
    finally:
        channel.exchange_delete(exchange)
        connection.close()
