# WireMock — fake Amazon SP-API cho sce-ops

Instance này giả SP-API (Fulfillment Inbound v2024-03-20 + Reports) và LWA, để
`samx-apps-sce-ops` test được luồng đầy đủ mà không chạm Amazon.

## Bố cục — và vì sao nó quan trọng

```
mappings/     ← WireMock TỰ ĐỘNG NẠP toàn bộ, đệ quy, lúc khởi động
scenarios/    ← KHÔNG được nạp; import qua Admin API khi cần
```

**Chỉ success path được nằm trong `mappings/`.** Đây không phải chuyện gọn gàng
— nó là một cái bẫy đã sập:

WireMock chọn stub theo **priority số nhỏ thắng**. Scenario tiêm lỗi có priority
3–4, base success có priority 10. Khi `scenarios/` còn nằm trong `mappings/`,
baseline có 68 mapping và các scenario lỗi **đè** base vĩnh viễn. Kết quả
(2026-09-03): `createInboundPlan` luôn trả 500 từ
`inbound-create-lost-then-found`, `listInboundPlans` trả một plan tên khác, nên
sce-ops kết luận "request chưa landed", retry, lại 500 — vòng lặp chạy 3 ngày,
8 dòng operation, mà code phía sce-ops **không sai một chỗ nào**.

Thêm nữa, `mappings/base/` từng có **hai** file base inbound (`inbound-plan` và
`inbound-sandbox`) tranh nhau 9 path ở cùng priority 10 — kết quả không xác
định. Giờ baseline chỉ có một, bản còn lại nằm ở
`scenarios/alternates/inbound-base-short-ids.json`.

## Baseline (16 mapping)

| File | Nội dung |
|---|---|
| `lwa-token.json` | `POST /auth/o2/token` → `wm-test-token` |
| `inbound-sandbox.json` | 11 operation Fulfillment Inbound. Response **trích tự động** từ `x-amzn-api-sandbox` trong model chính thức của Amazon, nên field và format id (`wf…`/`po…`/`pg…`/`pl…`/`sh…`) trung thực |
| `inbound-seed-seedwit2-req-17.json` | ghi đè `listPackingGroupItems` bằng **msku thật** của WH Transfer Request đang test |
| `create-report.json`, `get-document.json`, `download-file.json` | base cho Reports API (job sync) |

### Một chỗ đã sửa khi trích từ model

Sandbox của Amazon trả `pagination.nextToken` **cố định** `"nextPaginationToken"`
cho cả bốn list operation. Client loop theo token nên gặp response đó là **loop
vô hạn** — đó là lý do trỏ client vào sandbox thật sẽ treo. Baseline đã bỏ
`pagination`. Hành vi đó được giữ lại có chủ đích trong
`scenarios/inbound-pagination-loop.json` để test rằng client từ chối thay vì spin.

## Dữ liệu seed: SEEDWIT2-REQ-17

`listPackingGroupItems` phải trả về **đúng msku của request đang test**, nếu
không sce-ops dừng ở Step 3 với `amazon.msku_not_in_packing_group` — guard làm
đúng, vì "Amazon" thật sự không xếp SKU đó vào group nào.

Giá trị dưới đây lấy từ SCM dev, xác minh 2026-09-03:

| | |
|---|---|
| request id / code | `SEEDWIT2-REQ-17` / `Gao 3PL_Amazon_20Jul26` |
| status | `WH_PACKED` |
| msku 1 | `SEED2-BEAR_LABEL_AUTO23755_165122` · fnsku `X009DBE387` · 500 (box 1, 19.4kg, 60×40×40) |
| msku 2 | `SEED2-PRODUCT_LABEL_BRA___MAI_1112_167132` · fnsku `X000905FD2` · 400 (box 2, 17.8kg, 60×40×40) |

`asin` là placeholder: `sale_variant.asin` NULL cho cả hai dòng, mà model của
Amazon lại bắt buộc field này — sce-ops không đọc nó nên không ảnh hưởng.

**Đổi sang request khác thì phải sửa file seed này**, và `plan name` mà sce-ops
tìm khi recovery là `"WH Transfer " + request code`.

Câu SQL lấy lại dữ liệu:

```sql
SELECT d.seller_sku, d.fnsku, sum(bi.qty_in_box) AS qty
FROM warehouse_inventory_transfer_request r
JOIN warehouse_inventory_transfer_request_detail d ON d.request_id = r.id
JOIN warehouse_inventory_transfer_box_item bi ON bi.request_detail_id = d.id
WHERE r.id = 'SEEDWIT2-REQ-17'
GROUP BY d.seller_sku, d.fnsku;
```

## Nạp scenario khi cần

Baseline là success path. Muốn tiêm lỗi thì import **đúng một** scenario, và
**hoàn tác bằng `POST /__admin/reset`** (đưa về baseline từ file).

```sh
URL=https://wiremock.zeabur.app
curl -sS -X POST "$URL/__admin/reset"                                    # về baseline
curl -sS -X POST "$URL/__admin/mappings/import" \
     --data-binary @scenarios/inbound-operation-failed.json              # tiêm 1 scenario
```

Từ repo sce-ops có target làm sẵn, kèm **đếm lại số mapping và fail nếu lệch** —
biến một cuộc hijack âm thầm thành lỗi thấy ngay:

```sh
make mock-load MOCK_URL=$URL
make mock-load MOCK_URL=$URL SCENARIO=inbound-operation-failed
```

### Scenario inbound

| Scenario | Tiêm gì | Chứng minh |
|---|---|---|
| `inbound-poll-in-progress-then-success` | 2× `IN_PROGRESS` rồi `SUCCESS` | poll chờ đúng, không lao qua |
| `inbound-operation-failed` | `FAILED` + `operationProblems` | FAILED là terminal, báo ngay lý do của Amazon |
| `inbound-poll-429-then-success` | 429 + `Retry-After` | nhánh reactive của limiter |
| `inbound-create-500` | 500 ở `createInboundPlan` | POST 5xx **không** retry in-process; asynq lo |
| `inbound-create-lost-then-found` | 500 + `listInboundPlans` có plan khớp tên | reconcile nhận plan đã tạo, không tạo trùng |
| `inbound-multiple-packing-options` | 2 option `OFFERED` | lấy cái đầu, log hết candidate |
| `inbound-pagination-loop` | `nextToken` cố định | client báo `ErrPaginationStuck`, không spin |

`inbound-create-lost-then-found` dùng tên plan `WH Transfer QE_Amazon_01Jan26`
nên **không** khớp `SEEDWIT2-REQ-17` — đó là chủ ý: nó test nhánh "0 khớp".
Muốn test nhánh "adopt" thì sửa tên trong scenario thành
`WH Transfer Gao 3PL_Amazon_20Jul26`.

## Lưu ý vận hành

- `POST /__admin/reset` phục hồi về baseline **từ file**, nên là cách hoàn tác.
- `DELETE /__admin/mappings` trả **500** trên instance Zeabur — đừng dựa vào nó.
- Container không mount `mappings/` từ host: baseline đến từ image, nên **sửa
  file là phải deploy lại** mới có hiệu lực.
