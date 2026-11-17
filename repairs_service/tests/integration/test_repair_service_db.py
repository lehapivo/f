"""ПР8, доп. задание: бизнес-логика ремонта вместе с настоящей PostgreSQL."""
from uuid import uuid4

import pytest
from sqlalchemy.orm import sessionmaker

from app.errors import ConflictError
from app.messaging import MemoryPublisher
from app.models.repair import PartsStatus, RepairStatus
from app.repositories.db_repair_repo import PartsStateRepo, RepairRepo
from app.services.repair_service import RepairService

pytestmark = pytest.mark.integration


def test_repair_lifecycle_with_parts_state_in_postgres(db_session):
    service = RepairService(RepairRepo(db_session), PartsStateRepo(db_session), MemoryPublisher())
    order_id = uuid4()
    service.on_order_approved({
        "order_id": str(order_id), "vehicle_id": str(uuid4()),
        "works": [{"code": "W-01", "name": "Замена колодок", "price": 2500}],
        "parts": [{"sku": "BP-001", "name": "Колодки", "qty": 1, "price": 3500}]})
    repair_id = service.list(order_id=order_id)[0].id

    with pytest.raises(ConflictError):                       # запчасти еще не зарезервированы
        service.start(repair_id, "Петров И.В.")
    service.on_parts_reserved({"order_id": str(order_id)})
    service.start(repair_id, "Петров И.В.")
    service.complete(repair_id, "Колодки заменены")

    with sessionmaker(bind=db_session.get_bind())() as other:     # проверка через новое подключение
        saved = RepairRepo(other).get(repair_id)
        parts_state = PartsStateRepo(other).find(order_id)
    assert saved.status == RepairStatus.COMPLETED
    assert (saved.mechanic, saved.note) == ("Петров И.В.", "Колодки заменены")
    assert saved.started_at is not None and saved.completed_at >= saved.started_at
    assert parts_state.status == PartsStatus.RESERVED
    assert service.publisher.keys() == ["repair.started", "repair.completed"]
