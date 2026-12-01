"""Residential promotion drafts, reviewed snapshots and atomic releases.

PostgreSQL owns publication, expiry and rollback. No campaign naming or external
source edits are exposed here; request identities are supplied by authentication.
"""
from contextlib import asynccontextmanager
from datetime import date
from decimal import Decimal
import json
import re
from typing import Annotated, Literal
from uuid import UUID

import asyncpg
from fastapi import Depends, Query, Request
from pydantic import AfterValidator, AwareDatetime, BaseModel, BeforeValidator, ConfigDict, Field, StringConstraints, model_validator

from .auth import Actor, failure
from .finance import Money, Reason, nonblank

Locale = Annotated[str, StringConstraints(pattern=r"^[a-zA-Z]{2,3}(?:-[a-zA-Z0-9]{2,8})*$")]
Text = Annotated[str, StringConstraints(strict=True, max_length=20000, pattern=r"^[^\x00]*$")]
LocalizedText = dict[Locale, Text]
SourceId = Annotated[str, StringConstraints(strict=True, min_length=1, max_length=200), AfterValidator(nonblank)]
Revision = Annotated[int, Field(strict=True, ge=1, le=2147483647)]
BenefitType = Literal["discount_amount", "discount_pct", "free_transfer_fee", "free_common_fee", "furniture", "cashback", "rate_subsidy", "gift", "other"]
BenefitUnit = Literal["THB", "percent", "months", "items"]
PromotionTier = Literal["campaign", "corporate", "brand", "project_group", "project"]
Audience = Literal["general", "livnex", "rentnex", "rentnex_invest", "existing_resident", "investor"]
ShortLocalized = dict[Locale, Annotated[str, StringConstraints(strict=True, max_length=300, pattern=r"^[^\x00]*$")]]
UnitNote = dict[Locale, Annotated[str, StringConstraints(strict=True, max_length=2000, pattern=r"^[^\x00]*$")]]
CampaignSlug = Annotated[str, StringConstraints(strict=True, max_length=120, pattern=r"^[a-z0-9]+(?:-[a-z0-9]+)*$")]
ProgrammeKey = Annotated[str, StringConstraints(strict=True, max_length=80, pattern=r"^[A-Za-z][A-Za-z0-9_-]*$")]
PromotionCode = Annotated[str, StringConstraints(strict=True, pattern=r"^[A-Z0-9][A-Z0-9_-]{0,79}$")]


def offset_timestamp(value):
    if not isinstance(value, str) or not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}(?::[0-9]{2}(?:\.[0-9]+)?)?(?:Z|[+-][0-9]{2}:[0-9]{2})", value):
        raise ValueError("เวลาต้องเป็นข้อความ ISO 8601 พร้อมเขตเวลา")
    return value


OffsetTimestamp = Annotated[AwareDatetime, BeforeValidator(offset_timestamp)]


class Input(BaseModel):
    model_config = ConfigDict(extra="forbid")


class PromotionTarget(Input):
    type: Literal["project", "brand", "project_group", "commercial_type"]
    id: UUID | SourceId

    @model_validator(mode="after")
    def typed_reference(self):
        if self.type != "project_group":
            try:
                self.id = UUID(str(self.id))
            except ValueError:
                raise ValueError("รหัสโครงการ แบรนด์ หรือแบบที่อยู่อาศัยไม่ถูกต้อง") from None
        else:
            self.id = str(self.id)
        return self


class BenefitItem(Input):
    benefit_type: BenefitType
    benefit_value: Money | None = None
    benefit_unit: BenefitUnit | None = None
    label: ShortLocalized = Field(default_factory=dict)

    @model_validator(mode="after")
    def percentage(self):
        if self.benefit_type == "discount_pct" and self.benefit_value is not None and Decimal(self.benefit_value) > 100:
            raise ValueError("ส่วนลดร้อยละต้องไม่เกิน 100")
        return self


class PromotionScope(Input):
    promotion_tier: PromotionTier | None = None
    project_id: UUID | None = None
    owning_brand_id: UUID | None = None
    owning_project_group_id: SourceId | None = None
    programme_key: ProgrammeKey | None = None
    all_active_projects: Annotated[bool, Field(strict=True)] = False
    targets: list[PromotionTarget] = Field(default_factory=list, max_length=100)
    excluded_project_ids: list[UUID] = Field(default_factory=list, max_length=100)

    @model_validator(mode="after")
    def exact_owner(self):
        tier = self.promotion_tier or ("brand" if self.owning_brand_id else "project")
        object.__setattr__(self, "promotion_tier", tier)
        owners = (self.project_id is not None, self.owning_brand_id is not None, self.owning_project_group_id is not None)
        if owners != {"project": (True, False, False), "brand": (False, True, False),
                      "project_group": (False, False, True), "corporate": (False, False, False),
                      "campaign": (False, False, False)}[tier]:
            raise ValueError("กรุณาระบุเจ้าของให้ตรงกับระดับโปรโมชัน")
        if self.programme_key is not None and tier != "corporate":
            raise ValueError("ระบุโปรแกรมได้เฉพาะโปรโมชันระดับองค์กร")
        if self.all_active_projects and tier not in {"corporate", "campaign"}:
            raise ValueError("เลือกทุกโครงการได้เฉพาะแคมเปญหรือโปรโมชันระดับองค์กร")
        if self.all_active_projects and self.targets:
            raise ValueError("เลือกทุกโครงการหรือระบุขอบเขตอย่างใดอย่างหนึ่ง")
        if len(set(self.excluded_project_ids)) != len(self.excluded_project_ids):
            raise ValueError("โครงการที่ยกเว้นต้องไม่ซ้ำกัน")
        return self


class SavedPromotionScope(Input):
    promotion_id: UUID
    expected_revision: Revision
    programme_key: ProgrammeKey | None = None
    all_active_projects: Annotated[bool | None, Field(strict=True)] = None
    targets: list[PromotionTarget] = Field(default_factory=list, max_length=100)
    excluded_project_ids: list[UUID] = Field(default_factory=list, max_length=100)

    @model_validator(mode="after")
    def distinct_exclusions(self):
        if self.all_active_projects and self.targets:
            raise ValueError("เลือกทุกโครงการหรือระบุขอบเขตอย่างใดอย่างหนึ่ง")
        if len(set(self.excluded_project_ids)) != len(self.excluded_project_ids):
            raise ValueError("โครงการที่ยกเว้นต้องไม่ซ้ำกัน")
        return self


class DraftFields(PromotionScope):
    campaign_name: ShortLocalized = Field(default_factory=dict)
    campaign_slug: CampaignSlug | None = None
    ads_campaign_code: Annotated[str, StringConstraints(strict=True, max_length=200, pattern=r"^[^\x00]*$")] | None = None
    highlight_badge: ShortLocalized = Field(default_factory=dict)
    unit_scope_note: UnitNote = Field(default_factory=dict)
    benefit_items: list[BenefitItem] = Field(default_factory=list, max_length=20)
    audience: Audience = "general"
    booking_from: date | None = None
    booking_to: date | None = None
    transfer_from: date | None = None
    transfer_to: date | None = None
    title: LocalizedText = Field(default_factory=dict)
    summary: LocalizedText = Field(default_factory=dict)
    conditions_public: LocalizedText = Field(default_factory=dict)
    legal_terms: LocalizedText = Field(default_factory=dict)
    disclaimer: LocalizedText = Field(default_factory=dict)
    benefit_type: BenefitType = "other"
    benefit_value: Money | None = None
    benefit_unit: BenefitUnit | None = None
    stackable: Annotated[bool, Field(strict=True)] = False
    priority: Annotated[int, Field(strict=True, ge=0, le=2147483647)] = 100
    starts_at: OffsetTimestamp
    ends_at: OffsetTimestamp
    source_offer_key: SourceId | None = None

    @model_validator(mode="after")
    def coherent(self):
        if self.benefit_items:
            primary = self.benefit_items[0]
            self.benefit_type, self.benefit_value, self.benefit_unit = primary.benefit_type, primary.benefit_value, primary.benefit_unit
        if self.ends_at <= self.starts_at:
            raise ValueError("เวลาสิ้นสุดต้องอยู่หลังเวลาเริ่มต้น")
        if self.benefit_type == "discount_pct" and self.benefit_value is not None and Decimal(self.benefit_value) > 100:
            raise ValueError("ส่วนลดร้อยละต้องไม่เกิน 100")
        return self


class PromotionSuggestion(Input):
    kind: Literal['project', 'brand']
    ref: Annotated[str, StringConstraints(strict=True, min_length=1, max_length=200, pattern=r'^[^\x00-\x1f/\\]+$')]
    phase: SourceId | None = None
    candidate_id: UUID
    source: Literal['website', 'km']


class CreatePromotion(DraftFields):
    synthetic: Annotated[bool, Field(strict=True)] = True
    suggestion: PromotionSuggestion | None = None
    code: Annotated[PromotionCode | None, BeforeValidator(lambda value: None if isinstance(value, str) and not value.strip() else value)] = None


class PatchPromotion(Input):
    expected_revision: Revision
    programme_key: ProgrammeKey | None = None
    all_active_projects: Annotated[bool | None, Field(strict=True)] = None
    campaign_name: ShortLocalized | None = None
    campaign_slug: CampaignSlug | None = None
    ads_campaign_code: Annotated[str, StringConstraints(strict=True, max_length=200, pattern=r"^[^\x00]*$")] | None = None
    highlight_badge: ShortLocalized | None = None
    unit_scope_note: UnitNote | None = None
    benefit_items: list[BenefitItem] | None = Field(default=None, max_length=20)
    audience: Audience | None = None
    targets: list[PromotionTarget] | None = Field(default=None, max_length=100)
    excluded_project_ids: list[UUID] | None = Field(default=None, max_length=100)
    booking_from: date | None = None
    booking_to: date | None = None
    transfer_from: date | None = None
    transfer_to: date | None = None
    title: LocalizedText | None = None
    summary: LocalizedText | None = None
    conditions_public: LocalizedText | None = None
    legal_terms: LocalizedText | None = None
    disclaimer: LocalizedText | None = None
    benefit_type: BenefitType | None = None
    benefit_value: Money | None = None
    benefit_unit: BenefitUnit | None = None
    stackable: Annotated[bool | None, Field(strict=True)] = None
    priority: Annotated[int | None, Field(strict=True, ge=0, le=2147483647)] = None
    starts_at: OffsetTimestamp | None = None
    ends_at: OffsetTimestamp | None = None
    source_offer_key: SourceId | None = None

    @model_validator(mode="after")
    def explicit_change(self):
        changed = self.model_fields_set - {"expected_revision"}
        if self.all_active_projects and self.targets:
            raise ValueError("เลือกทุกโครงการหรือระบุขอบเขตอย่างใดอย่างหนึ่ง")
        if self.excluded_project_ids and len(set(self.excluded_project_ids)) != len(self.excluded_project_ids):
            raise ValueError("โครงการที่ยกเว้นต้องไม่ซ้ำกัน")
        nullable = {"benefit_value", "benefit_unit", "source_offer_key", "booking_from", "booking_to", "transfer_from", "transfer_to", "programme_key", "campaign_slug", "ads_campaign_code"}
        if not changed or any(getattr(self, key) is None for key in changed - nullable):
            raise ValueError("ระบุฟิลด์ที่ต้องการแก้ไข ข้อความว่างให้ใช้แผนที่ภาษาแทน null")
        if self.starts_at and self.ends_at and self.ends_at <= self.starts_at:
            raise ValueError("เวลาสิ้นสุดต้องอยู่หลังเวลาเริ่มต้น")
        if self.benefit_type == "discount_pct" and self.benefit_value is not None and Decimal(self.benefit_value) > 100:
            raise ValueError("ส่วนลดร้อยละต้องไม่เกิน 100")
        return self


class ReviewPromotion(Input):
    expected_revision: Revision
    review_revision: Revision | None = None
    review_type: Literal["DATA", "LEGAL"]
    decision: Literal["APPROVED", "REVOKED"]
    expected_scope_hash: Annotated[str, StringConstraints(strict=True, pattern=r"^[0-9a-f]{64}$")] | None = None
    evidence: Annotated[str, StringConstraints(strict=True, min_length=1, max_length=4000), AfterValidator(nonblank)]
    change_reason: Reason

    @model_validator(mode="after")
    def current_approval(self):
        if self.decision == "APPROVED" and self.expected_scope_hash is None:
            raise ValueError("The displayed project scope is required for approval")
        if self.decision == "APPROVED" and self.review_revision not in (None, self.expected_revision):
            raise ValueError("อนุมัติได้เฉพาะฉบับร่างปัจจุบัน")
        return self


class PublishPromotion(Input):
    expected_revision: Revision
    expected_published_version_id: UUID | None
    change_reason: Reason


class PromotionBanner(Input):
    expected_revision: Revision
    asset_id: UUID | None


class ReleaseMember(Input):
    entity_type: Literal["brand", "project", "promotion"]
    entity_id: UUID
    expected_updated_at: OffsetTimestamp | None = None
    expected_revision: Revision | None = None
    expected_published_version_id: UUID | None

    @model_validator(mode="after")
    def version_for_entity(self):
        if self.entity_type == "promotion":
            valid = self.expected_revision is not None and self.expected_updated_at is None
        else:
            valid = self.expected_updated_at is not None and self.expected_revision is None
        if not valid:
            raise ValueError("กรุณาระบุรุ่นฉบับร่างตามประเภทข้อมูล")
        return self


class PublishRelease(Input):
    demo_mode: Annotated[bool, Field(strict=True)] = False
    members: list[ReleaseMember] = Field(min_length=1, max_length=100)
    change_reason: Reason

    @model_validator(mode="after")
    def distinct_members(self):
        identities = {(member.entity_type, member.entity_id) for member in self.members}
        if len(identities) != len(self.members):
            raise ValueError("ชุดเผยแพร่ต้องไม่ระบุรายการซ้ำ")
        return self


class RollbackRelease(Input):
    change_reason: Reason


class PromotionFilters(Input):
    status: Literal["all", "live", "draft", "paused"] | None = None
    tier: PromotionTier | None = None
    brand_id: UUID | None = None
    project_group_id: SourceId | None = None
    q: Annotated[str, StringConstraints(strict=True, max_length=200, pattern=r"^[^\x00]*$")] | None = None
    project_id: UUID | None = None
    limit: int = Field(default=50, ge=1, le=100)
    offset: int = Field(default=0, ge=0, le=100000)


def register_promotion_routes(app, admin, writer, publisher, consumer, database, settings):
    @asynccontextmanager
    async def connection(request, actor):
        try:
            async with database(request, actor) as db:
                yield db
        except asyncpg.PostgresError as error:
            if error.constraint_name == "promotion_code_capacity":
                raise failure(422, "promotion_code_capacity", "รหัสอัตโนมัติของระดับนี้เต็มแล้วสำหรับเดือนนี้ กรุณากำหนดรหัสโปรโมชันเอง") from None
            if error.constraint_name == "public_promotions_code_key":
                raise failure(409, "duplicate", "รหัสโปรโมชันนี้มีผู้ใช้แล้ว กรุณาเปลี่ยนรหัสหรือเลือกให้ระบบสร้างรหัสอัตโนมัติ") from None
            if error.sqlstate in {"22023", "22P02", "23503"}:
                raise failure(422, "invalid_promotion_data", "กรุณาตรวจข้อมูลโปรโมชั่น โครงการ และช่วงเวลา") from None
            raise

    def query(request, allowed=()):
        if set(request.query_params) - set(allowed) or any(len(request.query_params.getlist(key)) != 1 for key in request.query_params):
            raise failure(422, "invalid_promotion_filter", "ตัวกรองไม่รองรับหรือระบุชื่อซ้ำ")

    async def rpc(request, actor, statement, *args, mutation=False):
        if mutation and settings.environment not in {"local", "hosted-test"}:
            raise failure(403, "promotion_demo_only", "ขั้นตอนตรวจสอบตัวอย่างเปิดใช้เฉพาะระบบภายในเครื่อง")
        async with connection(request, actor) as db:
            value = await db.fetchval(statement, *args)
        result = json.loads(value) if isinstance(value, str) else value
        if result is None:
            raise failure(404, "promotion_not_found", "ไม่พบรายการที่มีสิทธิ์เข้าถึง")
        return {"data": result}

    prefix = "/v1/admin"

    @app.get(prefix + "/promotions/references")
    async def promotion_references(request: Request, actor: Actor = Depends(admin)):
        query(request)
        return await rpc(request, actor, "SELECT hub.promotion_references()::text")

    @app.post(prefix + "/promotions/resolve")
    async def promotion_resolve(body: PromotionScope | SavedPromotionScope, request: Request, actor: Actor = Depends(admin)):
        query(request)
        optional = {"promotion_tier", "owning_project_group_id", "programme_key", "all_active_projects"} - body.model_fields_set
        return await rpc(request, actor, "SELECT hub.promotion_resolve($1::jsonb)::text", body.model_dump(mode="json", exclude=optional))

    @app.get(prefix + "/promotions")
    async def promotion_list(request: Request, filters: Annotated[PromotionFilters, Query()], actor: Actor = Depends(admin)):
        query(request, ("project_id", "tier", "brand_id", "project_group_id", "q", "status", "limit", "offset"))
        return await rpc(request, actor, "SELECT hub.promotion_read($1,$2::jsonb)::text", None, filters.model_dump(mode="json", exclude_none=True))

    @app.get(prefix + "/promotions/{promotion_id}")
    async def promotion_detail(promotion_id: UUID, request: Request, actor: Actor = Depends(admin)):
        query(request)
        return await rpc(request, actor, "SELECT hub.promotion_read($1,$2::jsonb)::text", promotion_id, {})

    async def command(request, actor, action, promotion_id, body):
        query(request)
        # Omitted tiers identify legacy callers whose owner/target union is preserved.
        inferred = {"promotion_tier"} if isinstance(body, CreatePromotion) and "promotion_tier" not in body.model_fields_set else set()
        return await rpc(request, actor, "SELECT hub.promotion_command($1,$2,$3::jsonb)::text", action, promotion_id,
                         body.model_dump(mode="json", exclude=inferred, exclude_unset=isinstance(body, PatchPromotion)), mutation=True)

    @app.post(prefix + "/promotions", status_code=201)
    async def promotion_create(body: CreatePromotion, request: Request, actor: Actor = Depends(writer)):
        return await command(request, actor, "create", None, body)

    @app.patch(prefix + "/promotions/{promotion_id}")
    async def promotion_update(promotion_id: UUID, body: PatchPromotion, request: Request, actor: Actor = Depends(writer)):
        return await command(request, actor, "update", promotion_id, body)

    @app.put(prefix + "/promotions/{promotion_id}/banner")
    async def promotion_banner(promotion_id: UUID, body: PromotionBanner, request: Request, actor: Actor = Depends(writer)):
        query(request)
        return await rpc(request, actor, "SELECT hub.set_promotion_draft_banner($1,$2,$3)::text",
                         promotion_id, body.expected_revision, body.asset_id, mutation=True)

    @app.post(prefix + "/promotions/{promotion_id}/review")
    async def promotion_review(promotion_id: UUID, body: ReviewPromotion, request: Request, actor: Actor = Depends(publisher)):
        return await command(request, actor, "review", promotion_id, body)

    @app.post(prefix + "/promotions/{promotion_id}/publish")
    async def promotion_publish(promotion_id: UUID, body: PublishPromotion, request: Request, actor: Actor = Depends(publisher)):
        return await command(request, actor, "publish", promotion_id, body)

    @app.post(prefix + "/promotions/{promotion_id}/withdraw")
    async def promotion_withdraw(promotion_id: UUID, body: PublishPromotion, request: Request, actor: Actor = Depends(publisher)):
        return await command(request, actor, "withdraw", promotion_id, body)

    @app.get(prefix + "/releases/candidates")
    async def release_candidates(request: Request, demo_mode: Literal["true", "false"] = "false", actor: Actor = Depends(admin)):
        query(request, ("demo_mode",))
        return await rpc(request, actor, "SELECT hub.release_candidates($1)::text", demo_mode == "true")

    @app.get(prefix + "/releases")
    async def release_list(request: Request, actor: Actor = Depends(admin)):
        query(request)
        return await rpc(request, actor, "SELECT hub.release_read($1)::text", None)

    @app.get(prefix + "/releases/{release_id}")
    async def release_detail(release_id: UUID, request: Request, actor: Actor = Depends(admin)):
        query(request)
        return await rpc(request, actor, "SELECT hub.release_read($1)::text", release_id)

    @app.post(prefix + "/releases/publish")
    async def release_publish(body: PublishRelease, request: Request, actor: Actor = Depends(publisher)):
        query(request)
        return await rpc(request, actor, "SELECT hub.release_publish($1::jsonb,$2,$3)::text",
                         [member.model_dump(mode="json") for member in body.members], body.change_reason, body.demo_mode, mutation=True)

    @app.post(prefix + "/releases/{release_id}/rollback")
    async def release_rollback(release_id: UUID, body: RollbackRelease, request: Request, actor: Actor = Depends(publisher)):
        query(request)
        return await rpc(request, actor, "SELECT hub.release_rollback($1,$2)::text", release_id, body.change_reason, mutation=True)


    @app.get("/v1/promotions")
    async def published_promotions(request: Request, project_id: Annotated[SourceId | None, Query()] = None,
                                   locale: Annotated[Locale, Query()] = "th", actor: Actor = Depends(consumer)):
        query(request, ("project_id", "locale"))
        async with connection(request, actor) as db:
            # Eligibility and stacking are resolved by the view before filtering.
            rows = await db.fetch("SELECT payload,version_no,published_at FROM public_api.read_promotions() "
                                  "WHERE ($1::text IS NULL OR public_project_id=$1) "
                                  "ORDER BY public_project_id,priority,code", project_id)
        items = []
        for row in rows:
            payload = row["payload"]
            if isinstance(payload, str):
                payload = json.loads(payload)
            payload = dict(payload)
            fallback = []
            for field in ("title", "summary", "conditions_public", "legal_terms", "disclaimer"):
                values = payload.get(field, {})
                if locale != "th" and not values.get(locale):
                    fallback.append(field)
                payload[field] = values.get(locale) or values.get("th", "")
            # Contract failures must not emit a promotion without its legal context.
            if not payload["legal_terms"].strip() or not payload["disclaimer"].strip():
                raise failure(503, "promotion_contract_invalid", "ข้อมูลเงื่อนไขโปรโมชั่นยังไม่ครบถ้วน")
            items.append({**payload, "meta": {"entity_version": row["version_no"], "published_at": row["published_at"],
                                              "locale": locale, "is_fallback_locale": bool(fallback),
                                              "fallback_indicator": {"missing": fallback}, "cache_ttl": 0}})
        return {"data": items, "meta": {"timezone": "Asia/Bangkok", "locale": locale, "cache_ttl": 0}}
