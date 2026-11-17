"""ПР8, доп. задание: бизнес-логика заказ-нарядов вместе с настоящей PostgreSQL."""
from uuid import uuid4

import pytest
from sqlalchemy.orm import sessionmaker

from app.messaging import MemoryPublisher
from app.models.order import OrderCreate, OrderStatus
from app.repositories.db_order_repo import OrderRepo
from app.services.order_service import OrderService

pytestmark = pytest.mark.integration

DIAGNOSTICS = {"faults": ["Износ передних колодок"],
               "works": [{"code": "W-01", "name": "Замена колодок", "price": 2500},
                         {"code": "W-02", "name": "Проточка дисков", "price": 1800}],
               "parts": [{"sku": "BP-001", "name": "Колодки", "qty": 2, "price": 3500}]}


class FakeClients:
    """Сервис клиентов подменен: проверяется связка сервис + БД, а не HTTP."""

    def __init__(self, vehicle_id, client_id):
        self.vehicle = {"id": str(vehicle_id), "client_id": str(client_id), "mileage": 50000}

    def get_vehicle(self, vehicle_id):
        return self.vehicle if str(vehicle_id) == self.vehicle["id"] else None


@pytest.fixture()
def ctx(db_session):
    client_id, vehicle_id = uuid4(), uuid4()
    service = OrderService(OrderRepo(db_session), MemoryPublisher(), FakeClients(vehicle_id, client_id))
    data = OrderCreate(client_id=client_id, vehicle_id=vehicle_id, complaint="Скрип тормозов", mileage=51000)
    reopen = sessionmaker(bind=db_session.get_bind(), expire_on_commit=False)
    return service, data, reopen


def test_created_order_is_saved_in_postgres(ctx):
    service, data, reopen = ctx
    order = service.create_order(data)
    with reopen() as other:                      # чтение через новое подключение к БД
        saved = OrderRepo(other).get(order.id)
    assert saved.status == OrderStatus.CREATED
    assert (saved.client_id, saved.mileage, saved.complaint) == (data.client_id, 51000, "Скрип тормозов")
    assert service.publisher.keys() == ["order.created"]


def test_diagnostics_and_partial_approval_are_saved(ctx):
    service, data, reopen = ctx
    order = service.create_order(data)
    service.on_diagnostics_completed({"order_id": str(order.id), **DIAGNOSTICS})
    service.approve(order.id, ["W-01"])
    with reopen() as other:
        saved = OrderRepo(other).get(order.id)
    assert saved.status == OrderStatus.APPROVED
    assert [w.code for w in saved.works] == ["W-01"]
    assert saved.estimate == 2500 + 2 * 3500
    assert saved.faults == ["Износ передних колодок"]
