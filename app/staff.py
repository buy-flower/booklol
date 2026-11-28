import csv
import io
import re

from flask import Blueprint, Response, abort, flash, redirect, render_template, request, url_for
from pymysql.err import IntegrityError


STATUSES = {
    "available": "可借",
    "for_sale": "可售",
    "on_loan": "已借出",
    "sold": "已售出",
    "lost": "遗失",
}
CONDITIONS = {"new": "全新", "good": "良好", "fair": "一般"}
EDITABLE_STATES = ("available", "for_sale", "lost")
NEW_STATES = ("available", "for_sale")
PAGE_SIZE = 30
ACTIVITY_RANGES = {
    "today": (0, "今天"),
    "7": (6, "最近 7 天"),
    "30": (29, "最近 30 天"),
    "90": (89, "最近 90 天"),
    "all": (None, "全部日期"),
}
LOAN_STATES = {"active": "借阅中", "overdue": "逾期", "returned": "已归还"}
SALE_STATES = {"paid": "已支付", "pending": "待支付", "cancelled": "已取消"}
LOAN_STATE_SQL = "CASE WHEN l.return_date IS NOT NULL THEN 'returned' WHEN l.due_date < CURRENT_DATE THEN 'overdue' ELSE 'active' END"
SALE_DATE_SQL = "CASE WHEN o.status = 'paid' THEN o.paid_at ELSE o.created_at END"
ITEM_COUNT_SQL = "(SELECT COUNT(*) FROM order_items i WHERE i.order_id = o.order_id)"


def like_pattern(term):
    return "%" + term.replace("!", "!!").replace("%", "!%").replace("_", "!_") + "%"


def activity_scope(section, days, status, term):
    if section == "sales":
        source = "FROM orders o JOIN members m USING (member_id)"
        date_field, state = SALE_DATE_SQL, "o.status"
        search = """
            EXISTS (
                SELECT 1 FROM order_items i JOIN copies c USING (copy_id)
                JOIN editions e USING (edition_id) JOIN works w USING (work_id)
                WHERE i.order_id = o.order_id AND (
                    w.title LIKE %s ESCAPE '!' OR c.barcode LIKE %s ESCAPE '!' OR e.isbn LIKE %s ESCAPE '!'
                )
            ) OR CAST(o.order_id AS CHAR) = %s
        """
    else:
        source = """
            FROM loans l JOIN members m USING (member_id)
            JOIN copies c USING (copy_id) JOIN editions e USING (edition_id) JOIN works w USING (work_id)
        """
        date_field, state = "l.loan_date", LOAN_STATE_SQL
        search = """
            w.title LIKE %s ESCAPE '!' OR c.barcode LIKE %s ESCAPE '!' OR e.isbn LIKE %s ESCAPE '!'
            OR CAST(l.loan_id AS CHAR) = %s
        """
    clauses, params = [], []
    if days is not None:
        clauses.append(f"({date_field}) >= CURRENT_DATE - INTERVAL %s DAY AND ({date_field}) < CURRENT_DATE + INTERVAL 1 DAY")
        params.append(days)
    if status:
        clauses.append(f"({state}) = %s")
        params.append(status)
    if term:
        clauses.append(f"(m.username LIKE %s ESCAPE '!' OR m.display_name LIKE %s ESCAPE '!' OR {search})")
        params.extend([like_pattern(term)] * 5 + [term.removeprefix("#")])
    where = " WHERE " + " AND ".join(clauses) if clauses else ""
    return source + where, tuple(params)


def activity_csv(section, records, page):
    output = io.StringIO(newline="")
    writer = csv.writer(output)

    def cell(value):
        if isinstance(value, str) and (value.startswith(("\t", "\r", "\n")) or value.lstrip().startswith(("=", "+", "-", "@"))):
            return "'" + value
        return value

    if section == "sales":
        writer.writerow(("订单号", "读者", "用户名", "交易时间", "状态", "件数", "订单金额"))
        for record in records:
            writer.writerow((record["order_id"], cell(record["display_name"]), cell(record["username"]),
                             record["event_date"], SALE_STATES[record["status"]], record["item_count"], record["total_amount"]))
    else:
        writer.writerow(("借阅号", "读者", "用户名", "作品", "副本条码", "借出日", "应还日", "归还日", "状态", "续借次数"))
        for record in records:
            writer.writerow((record["loan_id"], cell(record["display_name"]), cell(record["username"]), cell(record["title"]),
                             cell(record["barcode"]), record["loan_date"], record["due_date"], record["return_date"],
                             LOAN_STATES[record["status"]], record["renew_count"]))
    return Response(
        output.getvalue().encode("utf-8-sig"),
        content_type="text/csv; charset=utf-8",
        headers={"Content-Disposition": f'attachment; filename="booklol-{section}-page-{page}.csv"'},
    )


def register_staff(app, *, require_role, rows, transaction, lock_work, lock_copy, offer_to_queue, stock_conflict):
    staff = Blueprint("staff", __name__, url_prefix="/staff")

    @staff.get("")
    @require_role("clerk")
    def dashboard():
        metrics = rows(
            """
            SELECT COUNT(*) AS copies,
                   COALESCE(SUM(status = 'available'), 0) AS available,
                   COALESCE(SUM(status = 'for_sale'), 0) AS for_sale,
                   COALESCE(SUM(status = 'on_loan'), 0) AS on_loan,
                   COALESCE(SUM(status = 'sold'), 0) AS sold,
                   COALESCE(SUM(status = 'lost'), 0) AS lost,
                   (SELECT COUNT(*) FROM loans
                    WHERE return_date IS NULL AND due_date < CURRENT_DATE) AS overdue,
                   (SELECT COUNT(*) FROM reservations WHERE status = 'waiting') AS waiting,
                   (SELECT COALESCE(SUM(total_amount), 0) FROM orders
                    WHERE status = 'paid' AND paid_at >= CURRENT_DATE
                      AND paid_at < CURRENT_DATE + INTERVAL 1 DAY) AS today_sales
            FROM copies
            """
        )[0]
        return render_template("staff/dashboard.html", metrics=metrics)

    @staff.get("/activity")
    @require_role("clerk")
    def activity():
        section = "sales" if request.args.get("section") == "sales" else "loans"
        period = request.args.get("range", "30")
        if period not in ACTIVITY_RANGES:
            period = "30"
        statuses = SALE_STATES if section == "sales" else LOAN_STATES
        status = request.args.get("status", "")
        if status not in statuses:
            status = ""
        term = request.args.get("q", "").strip()[:100]
        page = min(100_000, max(1, request.args.get("page", 1, type=int)))
        source, params = activity_scope(section, ACTIVITY_RANGES[period][0], status, term)
        if section == "sales":
            metrics = f"""
                SELECT COUNT(*) AS total, COALESCE(SUM(o.status = 'paid'), 0) AS paid,
                       COALESCE(SUM(o.status = 'pending'), 0) AS pending,
                       COALESCE(SUM(o.status = 'cancelled'), 0) AS cancelled,
                       COALESCE(SUM(CASE WHEN o.status = 'paid' THEN o.total_amount END), 0) AS paid_total,
                       COALESCE(SUM(CASE WHEN o.status = 'paid' THEN {ITEM_COUNT_SQL} END), 0) AS sold_items
                {source}
            """
            listing = f"""
                SELECT o.order_id, m.display_name, m.username, o.status, o.total_amount,
                       {SALE_DATE_SQL} AS event_date, {ITEM_COUNT_SQL} AS item_count
                {source}
                ORDER BY event_date DESC, o.order_id DESC LIMIT %s OFFSET %s
            """
        else:
            metrics = f"""
                SELECT COUNT(*) AS total,
                       COALESCE(SUM(l.return_date IS NULL AND l.due_date >= CURRENT_DATE), 0) AS active,
                       COALESCE(SUM(l.return_date IS NULL AND l.due_date < CURRENT_DATE), 0) AS overdue,
                       COALESCE(SUM(l.return_date IS NOT NULL), 0) AS returned,
                       COALESCE(SUM(l.renew_count), 0) AS renewals
                {source}
            """
            listing = f"""
                SELECT l.loan_id, m.display_name, m.username, w.work_id, w.title, c.barcode,
                       l.loan_date, l.due_date, l.return_date, l.renew_count,
                       {LOAN_STATE_SQL} AS status
                {source}
                ORDER BY l.loan_date DESC, l.loan_id DESC LIMIT %s OFFSET %s
            """
        export = request.args.get("export") == "csv"
        with transaction() as cursor:
            if not export:
                cursor.execute(metrics, params)
                summary = cursor.fetchone()
            cursor.execute(listing, (*params, PAGE_SIZE + 1, (page - 1) * PAGE_SIZE))
            results = cursor.fetchall()
        if export:
            return activity_csv(section, results[:PAGE_SIZE], page)
        return render_template(
            "staff/activity.html", section=section, period=period, ranges=ACTIVITY_RANGES,
            status=status, statuses=statuses, term=term, page=page, summary=summary,
            records=results[:PAGE_SIZE], has_next=len(results) > PAGE_SIZE,
        )

    @staff.get("/activity/orders/<int:order_id>")
    @require_role("clerk")
    def order_detail(order_id):
        with transaction() as cursor:
            cursor.execute(
                """
                SELECT o.order_id, o.status, o.total_amount, o.created_at, o.paid_at, m.display_name, m.username
                FROM orders o JOIN members m USING (member_id) WHERE o.order_id = %s
                """,
                (order_id,),
            )
            order = cursor.fetchone()
            if order is None:
                abort(404)
            cursor.execute(
                """
                SELECT i.unit_price, c.barcode, e.isbn, w.title, w.work_id
                FROM order_items i JOIN copies c USING (copy_id)
                JOIN editions e USING (edition_id) JOIN works w USING (work_id)
                WHERE i.order_id = %s ORDER BY i.copy_id
                """,
                (order_id,),
            )
            items = cursor.fetchall()
        return render_template("staff/order_detail.html", order=order, items=items, statuses=SALE_STATES)

    @staff.get("/inventory")
    @require_role("clerk")
    def inventory():
        term = request.args.get("q", "").strip()[:100]
        status = request.args.get("status", "")
        if status not in STATUSES:
            status = ""
        page = min(100_000, max(1, request.args.get("page", 1, type=int)))
        pattern = like_pattern(term)
        copies = rows(
            """
            SELECT c.copy_id, c.barcode, c.status, c.copy_condition, c.acquired_at, c.note,
                   e.isbn, e.work_id, w.title
            FROM copies c JOIN editions e USING (edition_id) JOIN works w USING (work_id)
            WHERE (%s = '' OR c.barcode LIKE %s ESCAPE '!' OR w.title LIKE %s ESCAPE '!'
                   OR e.isbn LIKE %s ESCAPE '!')
              AND (%s = '' OR c.status = %s)
            ORDER BY c.copy_id DESC LIMIT %s OFFSET %s
            """,
            (term, pattern, pattern, pattern, status, status, PAGE_SIZE + 1, (page - 1) * PAGE_SIZE),
        )
        return render_template(
            "staff/inventory.html", copies=copies[:PAGE_SIZE], statuses=STATUSES, conditions=CONDITIONS,
            term=term, status=status, page=page, has_next=len(copies) > PAGE_SIZE,
        )

    def add_form(values, error=None, status=200):
        editions = rows(
            """
            SELECT e.isbn, w.title FROM editions e JOIN works w USING (work_id)
            ORDER BY w.title, e.isbn LIMIT 200
            """
        )
        return render_template(
            "staff/copy_form.html", mode="add", values=values, editions=editions,
            conditions=CONDITIONS, statuses=STATUSES, allowed=NEW_STATES, error=error,
        ), status

    @staff.route("/inventory/new", methods=["GET", "POST"])
    @require_role("clerk")
    def add_copy():
        if request.method == "GET":
            return add_form({"isbn": request.args.get("isbn", "")[:17], "copy_condition": "good", "status": "available"})
        values = {
            field: request.form.get(field, "").strip()
            for field in ("isbn", "barcode", "copy_condition", "status", "note")
        }
        if not 1 <= len(values["isbn"]) <= 17:
            return add_form(values, "请输入现有版本的 ISBN 或演示版本编号。", 400)
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,31}", values["barcode"]):
            return add_form(values, "条码应为 1–32 个字符，可使用英文字母、数字、句点、下划线和连字符。", 400)
        if values["copy_condition"] not in CONDITIONS or values["status"] not in NEW_STATES or len(values["note"]) > 200:
            return add_form(values, "请核对品相、初始状态和备注。", 400)
        editions = rows("SELECT edition_id, work_id FROM editions WHERE isbn = %s", (values["isbn"],))
        if not editions:
            return add_form(values, "未找到该版本，请核对 ISBN 或演示版本编号。", 400)
        edition = editions[0]
        try:
            with transaction() as cursor:
                lock_work(cursor, edition["work_id"])
                cursor.execute(
                    """
                    INSERT INTO copies (edition_id, barcode, copy_condition, status, acquired_at, note)
                    VALUES (%s, %s, %s, %s, CURRENT_DATE, %s)
                    """,
                    (edition["edition_id"], values["barcode"], values["copy_condition"], values["status"],
                     values["note"] or None),
                )
                copy_id = cursor.lastrowid
                transferred = values["status"] == "available" and offer_to_queue(cursor, edition["work_id"], copy_id)
        except IntegrityError as error:
            if error.args[0] != 1062:
                raise
            return add_form(values, "该条码已登记，请输入另一个条码。", 409)
        flash("副本已入库，并自动借给预约队首。" if transferred else "副本已入库。", "success")
        return redirect(url_for("staff.inventory", q=values["barcode"]), code=303)

    def copy_details(copy_id):
        copies = rows(
            """
            SELECT c.copy_id, c.barcode, c.status, c.copy_condition, c.note, e.isbn, e.work_id, w.title
            FROM copies c JOIN editions e USING (edition_id) JOIN works w USING (work_id)
            WHERE c.copy_id = %s
            """,
            (copy_id,),
        )
        if not copies:
            abort(404)
        return copies[0]

    def edit_form(copy, values, error=None, status=200):
        allowed = EDITABLE_STATES if copy["status"] in EDITABLE_STATES else (copy["status"],)
        return render_template(
            "staff/copy_form.html", mode="edit", copy=copy, values=values,
            conditions=CONDITIONS, statuses=STATUSES, allowed=allowed, error=error,
        ), status

    @staff.get("/inventory/<int:copy_id>/edit")
    @require_role("clerk")
    def edit_copy(copy_id):
        copy = copy_details(copy_id)
        return edit_form(copy, copy)

    @staff.post("/inventory/<int:work_id>/<int:copy_id>/edit")
    @require_role("clerk")
    def change_status(work_id, copy_id):
        values = {
            field: request.form.get(field, "").strip()
            for field in ("copy_condition", "status", "note")
        }
        if values["copy_condition"] not in CONDITIONS or values["status"] not in STATUSES or len(values["note"]) > 200:
            return edit_form(copy_details(copy_id), values, "请核对副本状态、品相和备注。", 400)
        with transaction() as cursor:
            copy = lock_copy(cursor, work_id, copy_id)
            previous = copy["status"]
            desired = values["status"]
            if request.form.get("previous_status") != previous:
                raise stock_conflict("副本状态已变化，请刷新后重新操作。")
            if desired != previous and (previous not in EDITABLE_STATES or desired not in EDITABLE_STATES):
                raise stock_conflict("借出或售出状态由借阅、归还和结账操作维护。")
            cursor.execute(
                "UPDATE copies SET status = %s, copy_condition = %s, note = %s WHERE copy_id = %s",
                (desired, values["copy_condition"], values["note"] or None, copy_id),
            )
            transferred = desired == "available" and previous != desired and offer_to_queue(cursor, work_id, copy_id)
        flash("副本已更新，并自动借给预约队首。" if transferred else "副本已更新。", "success")
        return redirect(url_for("staff.edit_copy", copy_id=copy_id), code=303)

    app.register_blueprint(staff)
