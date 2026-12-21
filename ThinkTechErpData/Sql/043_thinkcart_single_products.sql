-- ThinkCart: every sellable ERP product is its own web product. public.product_variant is dropped.
--
-- Before: a listing product (no parent, or the parent of its sizes) carried the web page, and each size was a
-- child product with a product_variant row (title, pack size, weight, compare-at price, order limits, ...).
-- Carts, order lines, campaign items, bundle items and pictures pointed at product_variant.id.
--
-- After: each size is a web product on its own, with its own slug, page and price; the variant settings live
-- on public.product; cart_item, campaign_item, bundle_item and product_image point at product_id;
-- ecom_order_item keeps product_id (variant_title becomes pack_label); analytics_event loses product_variant_id.
--
-- What happens to existing data (only where product_variant still exists):
--   * product_variant's settings are copied onto its product (title 'Default' becomes no pack label).
--   * A size whose parent was the listing inherits the parent's web fields it doesn't have yet: slug
--     (parent slug + '-' + pack label, made unique), web status (draft when the variant was inactive), texts,
--     SEO fields, featured flag, sort order, publish date, brand and category; plus the parent's tags, browse
--     categories, collection places, relations, coupon products and, when it has none of its own, pictures.
--   * Wishlist rows and reviews of a parent move to its default size (is_default, else the first).
--   * Parents that only grouped sizes (no product_variant of their own) are archived on the website.
--
-- Run after 038_thinkcart_storefront.sql, on every database that runs the ThinkCart API, together with the API
-- version that has no product variants. New databases run 038 then this script too. Idempotent: a second run
-- only makes sure the columns exist. Don't re-run 038 after this script (it would recreate product_variant and
-- fails on campaign_item's old index).

BEGIN;

-- =====================================================================
-- 1. Web sale settings on product
-- =====================================================================

ALTER TABLE public.product
    ADD COLUMN IF NOT EXISTS pack_label       TEXT NULL,                  -- "500g", "1kg", "15g x 24 pcs"
    ADD COLUMN IF NOT EXISTS pack_size        NUMERIC(10, 3) NULL,
    ADD COLUMN IF NOT EXISTS pack_unit        VARCHAR(10) NULL,
    ADD COLUMN IF NOT EXISTS weight_g         INTEGER NOT NULL DEFAULT 0,  -- shipping weight incl. packaging
    ADD COLUMN IF NOT EXISTS compare_at_price NUMERIC(12, 2) NULL,         -- NULL = mrp
    ADD COLUMN IF NOT EXISTS min_order_qty    INTEGER NOT NULL DEFAULT 1,
    ADD COLUMN IF NOT EXISTS max_order_qty    INTEGER NULL,
    ADD COLUMN IF NOT EXISTS allow_backorder  BOOLEAN NOT NULL DEFAULT FALSE;

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint
                   WHERE conname = 'ck_product_web_sale' AND conrelid = 'public.product'::regclass) THEN
        ALTER TABLE public.product
            ADD CONSTRAINT ck_product_web_sale CHECK (
                weight_g >= 0
                AND min_order_qty > 0
                AND (max_order_qty IS NULL OR max_order_qty >= min_order_qty)
                AND (compare_at_price IS NULL OR compare_at_price >= 0)
                AND (pack_unit IS NULL OR pack_unit IN ('g', 'kg', 'ml', 'l', 'pcs', 'box')));
    END IF;
END $$;

-- =====================================================================
-- 1b. Reporting views (thinkcart/database/analytics_views.sql) that read product_variant or its columns:
--     dropped here, recreated without variants in section 3 (only those that existed).
-- =====================================================================

CREATE TEMP TABLE tc_view ON COMMIT DROP AS
SELECT viewname::text AS name
FROM pg_views
WHERE schemaname = 'public'
  AND viewname IN ('v_order_item_facts', 'v_product_performance_30d', 'v_low_stock', 'v_expiring_stock');

DO $$
BEGIN
    IF to_regclass('public.product_variant') IS NOT NULL THEN
        DROP VIEW IF EXISTS public.v_product_performance_30d;   -- reads v_order_item_facts
        DROP VIEW IF EXISTS public.v_order_item_facts;
        DROP VIEW IF EXISTS public.v_low_stock;
        DROP VIEW IF EXISTS public.v_expiring_stock;
    ELSE
        DELETE FROM tc_view;   -- already migrated: leave the views as they are
    END IF;
END $$;

-- =====================================================================
-- 2. Move product_variant data (skipped when the table is already gone)
-- =====================================================================

DO $$
BEGIN
    IF to_regclass('public.product_variant') IS NULL THEN
        RAISE NOTICE 'public.product_variant does not exist: nothing to move.';
        RETURN;
    END IF;

    -- 2a. Variant settings onto the size's product. An invalid max (below min) is dropped.
    UPDATE public.product p
    SET pack_label       = nullif(nullif(trim(pv.title), ''), 'Default'),
        pack_size        = pv.pack_size,
        pack_unit        = pv.pack_unit,
        weight_g         = pv.weight_g,
        compare_at_price = pv.compare_at_price,
        min_order_qty    = pv.min_order_qty,
        max_order_qty    = CASE WHEN pv.max_order_qty >= pv.min_order_qty THEN pv.max_order_qty END,
        allow_backorder  = pv.allow_backorder
    FROM public.product_variant pv
    WHERE pv.product_id = p.product_id;

    -- Sizes under a parent listing, with the parent and whether this size is the parent's default.
    CREATE TEMP TABLE tc_size ON COMMIT DROP AS
    SELECT pv.id                AS variant_id,
           p.product_id         AS product_id,
           p.parent_product_id  AS parent_id,
           pv.status            AS variant_status,
           pv.sort_order        AS variant_sort,
           row_number() OVER (PARTITION BY p.parent_product_id
                              ORDER BY pv.is_default DESC, pv.sort_order, pv.id) = 1 AS is_default
    FROM public.product_variant pv
    JOIN public.product p ON p.product_id = pv.product_id
    WHERE p.parent_product_id IS NOT NULL;

    -- 2b. Web fields the size doesn't have yet come from its parent.
    UPDATE public.product p
    SET web_status        = coalesce(p.web_status,
                                     CASE WHEN s.variant_status = 'active' THEN l.web_status ELSE 'draft' END),
        listing_type      = coalesce(p.listing_type, CASE WHEN l.listing_type = 'bundle' THEN 'bundle' ELSE 'simple' END),
        short_description = coalesce(p.short_description, l.short_description),
        description       = coalesce(p.description, l.description),
        video_url         = coalesce(p.video_url, l.video_url),
        meta_title        = coalesce(p.meta_title, l.meta_title),
        meta_description  = coalesce(p.meta_description, l.meta_description),
        is_featured       = p.is_featured OR (l.is_featured AND s.is_default),
        sort_order        = CASE WHEN p.sort_order = 0 THEN l.sort_order * 100 + s.variant_sort ELSE p.sort_order END,
        published_at      = coalesce(p.published_at, l.published_at),
        brand_id          = coalesce(p.brand_id, l.brand_id),
        category_id       = coalesce(p.category_id, l.category_id),
        image_url         = coalesce(p.image_url, l.image_url)
    FROM tc_size s
    JOIN public.product l ON l.product_id = s.parent_id
    WHERE p.product_id = s.product_id;

    -- Slugs: parent slug + pack label (or product code), unique per organization (else + product id).
    -- Worked out in one go, so ux_product_slug never sees two equal slugs.
    CREATE TEMP TABLE tc_slug ON COMMIT DROP AS
    SELECT p.product_id, p.organization_id,
           trim(BOTH '-' FROM lower(regexp_replace(
               coalesce(l.slug, l.product_name) || '-' || coalesce(p.pack_label, p.product_code, p.product_id::text),
               '[^a-zA-Z0-9]+', '-', 'g'))) AS candidate
    FROM tc_size s
    JOIN public.product p ON p.product_id = s.product_id
    JOIN public.product l ON l.product_id = s.parent_id
    WHERE p.slug IS NULL;

    UPDATE public.product p
    SET slug = CASE
                   WHEN EXISTS (SELECT 1 FROM public.product o
                                WHERE o.organization_id = t.organization_id AND o.slug IS NOT NULL
                                  AND lower(o.slug) = t.candidate)
                     OR EXISTS (SELECT 1 FROM tc_slug other
                                WHERE other.organization_id = t.organization_id AND other.candidate = t.candidate
                                  AND other.product_id < t.product_id)
                   THEN t.candidate || '-' || t.product_id
                   ELSE t.candidate
               END
    FROM tc_slug t
    WHERE p.product_id = t.product_id;

    -- 2c. Pictures: a size's own pictures move to it; the parent's general pictures are copied to sizes
    --     that have none.
    UPDATE public.product_image pi
    SET product_id = pv.product_id
    FROM public.product_variant pv
    WHERE pi.product_variant_id = pv.id AND pi.product_id <> pv.product_id;

    INSERT INTO public.product_image (product_id, url, alt_text, sort_order, is_primary)
    SELECT s.product_id, pi.url, pi.alt_text, pi.sort_order, pi.is_primary
    FROM tc_size s
    JOIN public.product_image pi ON pi.product_id = s.parent_id AND pi.product_variant_id IS NULL
    WHERE NOT EXISTS (SELECT 1 FROM public.product_image own WHERE own.product_id = s.product_id);

    -- 2d. Tags, browse categories, collections, relations and coupon products of the parent apply to each size.
    INSERT INTO public.product_tag (product_id, tag_id)
    SELECT s.product_id, pt.tag_id FROM tc_size s JOIN public.product_tag pt ON pt.product_id = s.parent_id
    ON CONFLICT DO NOTHING;

    INSERT INTO public.product_category (product_id, category_id)
    SELECT s.product_id, pc.category_id FROM tc_size s JOIN public.product_category pc ON pc.product_id = s.parent_id
    ON CONFLICT DO NOTHING;

    INSERT INTO public.collection_product (collection_id, product_id, sort_order)
    SELECT cp.collection_id, s.product_id, cp.sort_order * 100 + s.variant_sort
    FROM tc_size s JOIN public.collection_product cp ON cp.product_id = s.parent_id
    ON CONFLICT DO NOTHING;

    INSERT INTO public.coupon_product (coupon_id, product_id)
    SELECT cp.coupon_id, s.product_id FROM tc_size s JOIN public.coupon_product cp ON cp.product_id = s.parent_id
    ON CONFLICT DO NOTHING;

    -- Relations: parent -> X becomes size -> X; X -> parent becomes X -> parent's default size.
    INSERT INTO public.product_relation (product_id, related_product_id, relation_type, sort_order)
    SELECT s.product_id, r.related_product_id, r.relation_type, r.sort_order
    FROM tc_size s JOIN public.product_relation r ON r.product_id = s.parent_id
    WHERE r.related_product_id <> s.product_id
    ON CONFLICT DO NOTHING;

    INSERT INTO public.product_relation (product_id, related_product_id, relation_type, sort_order)
    SELECT r.product_id, s.product_id, r.relation_type, r.sort_order
    FROM tc_size s JOIN public.product_relation r ON r.related_product_id = s.parent_id
    WHERE s.is_default AND r.product_id <> s.product_id
    ON CONFLICT DO NOTHING;

    -- 2e. Wishlists and reviews of a parent belong to its default size.
    INSERT INTO public.wishlist_item (customer_id, product_id, created_at)
    SELECT w.customer_id, s.product_id, w.created_at
    FROM tc_size s JOIN public.wishlist_item w ON w.product_id = s.parent_id
    WHERE s.is_default
    ON CONFLICT DO NOTHING;

    UPDATE public.product_review r
    SET product_id = s.product_id
    FROM tc_size s
    WHERE r.product_id = s.parent_id AND s.is_default;

    -- 2f. Parents that only grouped sizes: off the website, and out of every list that pointed at them.
    CREATE TEMP TABLE tc_group_parent ON COMMIT DROP AS
    SELECT DISTINCT s.parent_id AS product_id
    FROM tc_size s
    WHERE NOT EXISTS (SELECT 1 FROM public.product_variant own WHERE own.product_id = s.parent_id);

    UPDATE public.product SET web_status = 'archived'
    WHERE product_id IN (SELECT product_id FROM tc_group_parent) AND web_status IS NOT NULL;

    DELETE FROM public.wishlist_item      WHERE product_id IN (SELECT product_id FROM tc_group_parent);
    DELETE FROM public.collection_product WHERE product_id IN (SELECT product_id FROM tc_group_parent);
    DELETE FROM public.coupon_product     WHERE product_id IN (SELECT product_id FROM tc_group_parent);
    DELETE FROM public.product_relation
    WHERE product_id IN (SELECT product_id FROM tc_group_parent)
       OR related_product_id IN (SELECT product_id FROM tc_group_parent);

    -- A simple listing whose own variant was inactive was hidden; keep it hidden.
    UPDATE public.product p
    SET web_status = 'draft'
    FROM public.product_variant pv
    WHERE pv.product_id = p.product_id AND p.parent_product_id IS NULL
      AND pv.status = 'inactive' AND p.web_status = 'active';

    -- 2g. product_image: no more per-variant pictures.
    ALTER TABLE public.product_image DROP COLUMN product_variant_id;

    -- 2h. cart_item -> product_id.
    ALTER TABLE public.cart_item ADD COLUMN IF NOT EXISTS product_id INTEGER;
    UPDATE public.cart_item ci SET product_id = pv.product_id
    FROM public.product_variant pv WHERE pv.id = ci.product_variant_id;
    DELETE FROM public.cart_item WHERE product_id IS NULL;
    ALTER TABLE public.cart_item
        ALTER COLUMN product_id SET NOT NULL,
        DROP COLUMN product_variant_id,
        ADD CONSTRAINT cart_item_product_id_fkey
            FOREIGN KEY (product_id) REFERENCES public.product (product_id) ON DELETE CASCADE,
        ADD CONSTRAINT cart_item_cart_id_product_id_key UNIQUE (cart_id, product_id);

    -- 2i. ecom_order_item already has product_id: drop the variant, keep the size title as pack_label.
    ALTER TABLE public.ecom_order_item DROP COLUMN product_variant_id;
    ALTER TABLE public.ecom_order_item RENAME COLUMN variant_title TO pack_label;
    ALTER TABLE public.ecom_order_item ALTER COLUMN pack_label DROP NOT NULL;
    UPDATE public.ecom_order_item SET pack_label = NULL WHERE pack_label IN ('', 'Default');

    -- 2j. campaign_item -> product_id.
    ALTER TABLE public.campaign_item ADD COLUMN IF NOT EXISTS product_id INTEGER;
    UPDATE public.campaign_item ci SET product_id = pv.product_id
    FROM public.product_variant pv WHERE pv.id = ci.product_variant_id;
    DELETE FROM public.campaign_item WHERE product_id IS NULL;
    ALTER TABLE public.campaign_item DROP CONSTRAINT IF EXISTS campaign_item_pkey;
    ALTER TABLE public.campaign_item
        ALTER COLUMN product_id SET NOT NULL,
        DROP COLUMN product_variant_id,
        ADD CONSTRAINT campaign_item_product_id_fkey
            FOREIGN KEY (product_id) REFERENCES public.product (product_id) ON DELETE CASCADE,
        ADD CONSTRAINT campaign_item_pkey PRIMARY KEY (campaign_id, product_id);
    CREATE INDEX IF NOT EXISTS campaign_item_product_id_idx ON public.campaign_item (product_id);

    -- 2k. bundle_item -> bundle_product_id / component_product_id.
    ALTER TABLE public.bundle_item
        ADD COLUMN IF NOT EXISTS bundle_product_id    INTEGER,
        ADD COLUMN IF NOT EXISTS component_product_id INTEGER;
    UPDATE public.bundle_item bi
    SET bundle_product_id = b.product_id, component_product_id = c.product_id
    FROM public.product_variant b, public.product_variant c
    WHERE b.id = bi.bundle_variant_id AND c.id = bi.component_variant_id;
    DELETE FROM public.bundle_item WHERE bundle_product_id IS NULL OR component_product_id IS NULL;
    ALTER TABLE public.bundle_item DROP CONSTRAINT IF EXISTS bundle_item_pkey;
    ALTER TABLE public.bundle_item
        DROP COLUMN bundle_variant_id,
        DROP COLUMN component_variant_id,
        ALTER COLUMN bundle_product_id SET NOT NULL,
        ALTER COLUMN component_product_id SET NOT NULL,
        ADD CONSTRAINT bundle_item_bundle_product_id_fkey
            FOREIGN KEY (bundle_product_id) REFERENCES public.product (product_id) ON DELETE CASCADE,
        ADD CONSTRAINT bundle_item_component_product_id_fkey
            FOREIGN KEY (component_product_id) REFERENCES public.product (product_id),
        ADD CONSTRAINT bundle_item_pkey PRIMARY KEY (bundle_product_id, component_product_id),
        ADD CONSTRAINT ck_bundle_item_not_self CHECK (bundle_product_id <> component_product_id);

    -- 2l. analytics_event: the size's product replaces listing + variant (no foreign keys here).
    UPDATE public.analytics_event e SET product_id = pv.product_id
    FROM public.product_variant pv WHERE pv.id = e.product_variant_id;
    ALTER TABLE public.analytics_event DROP COLUMN product_variant_id;

    -- 2m. Gone.
    DROP TABLE public.product_variant;
END $$;

-- =====================================================================
-- 3. The reporting views dropped in 1b, per product (same as thinkcart/database/analytics_views.sql)
-- =====================================================================

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM tc_view WHERE name IN ('v_order_item_facts', 'v_product_performance_30d')) THEN
        EXECUTE $v$
            CREATE VIEW public.v_order_item_facts AS
            SELECT
              oi.id                                          AS order_item_id,
              oi.order_id,
              o.customer_id,
              o.status                                       AS order_status,
              o.channel,
              (o.placed_at AT TIME ZONE 'Asia/Dhaka')::date  AS order_date,
              oi.product_id,
              oi.sku,
              oi.product_name,
              oi.pack_label,
              oi.category_id,
              p.brand_id,
              oi.quantity,
              oi.list_price,
              oi.unit_price,
              oi.unit_cost,
              oi.line_total,
              oi.coupon_discount_share,
              oi.line_total - oi.coupon_discount_share                                         AS net_revenue,
              oi.line_total - oi.coupon_discount_share - oi.quantity * COALESCE(oi.unit_cost, 0) AS gross_profit,
              (oi.list_price - oi.unit_price) * oi.quantity                                    AS campaign_discount,
              oi.campaign_id,
              oi.is_free_gift,
              COALESCE(r.quantity_returned, 0)::int          AS quantity_returned
            FROM public.ecom_order_item oi
            JOIN public.ecom_order o     ON o.id = oi.order_id
            JOIN public.product p        ON p.product_id = oi.product_id
            LEFT JOIN (
              SELECT ri.order_item_id, sum(ri.quantity) AS quantity_returned
              FROM public.ecom_return_item ri
              JOIN public.ecom_return rt ON rt.id = ri.return_id
              WHERE rt.status NOT IN ('requested', 'rejected')
              GROUP BY ri.order_item_id
            ) r ON r.order_item_id = oi.id
        $v$;
    END IF;

    IF EXISTS (SELECT 1 FROM tc_view WHERE name = 'v_product_performance_30d') THEN
        EXECUTE $v$
            CREATE VIEW public.v_product_performance_30d AS
            WITH sales AS (
              SELECT product_id,
                     sum(quantity)          FILTER (WHERE order_status <> 'cancelled') AS units_booked,
                     sum(quantity)          FILTER (WHERE order_status = 'delivered')  AS units_delivered,
                     sum(net_revenue)       FILTER (WHERE order_status = 'delivered')  AS delivered_revenue,
                     sum(gross_profit)      FILTER (WHERE order_status = 'delivered')  AS delivered_gross_profit,
                     sum(quantity_returned)                                            AS units_returned
              FROM public.v_order_item_facts
              WHERE order_date >= (now() AT TIME ZONE 'Asia/Dhaka')::date - 30
              GROUP BY product_id
            ),
            events AS (
              SELECT product_id,
                     count(*) FILTER (WHERE event_name = 'product_view') AS product_views,
                     count(*) FILTER (WHERE event_name = 'add_to_cart')  AS add_to_carts
              FROM public.analytics_event
              WHERE event_name IN ('product_view', 'add_to_cart')
                AND occurred_at >= now() - interval '30 days'
                AND product_id IS NOT NULL
              GROUP BY product_id
            ),
            stock AS (
              SELECT product_id, sum(available_quantity) AS available
              FROM public.stock_balance
              GROUP BY product_id
            )
            SELECT
              p.product_id,
              p.product_code                                 AS sku,
              p.product_name,
              p.pack_label,
              p.web_status,
              c.category_name                                AS category,
              b.brand_name                                   AS brand,
              p.sale_price                                   AS price,
              p.last_purchase_cost                           AS cost_price,
              round(100 * (p.sale_price - p.last_purchase_cost) / NULLIF(p.sale_price, 0), 1) AS list_margin_pct,
              COALESCE(s.units_booked, 0)            AS units_booked,
              COALESCE(s.units_delivered, 0)         AS units_delivered,
              COALESCE(s.units_returned, 0)          AS units_returned,
              COALESCE(s.delivered_revenue, 0)       AS delivered_revenue,
              COALESCE(s.delivered_gross_profit, 0)  AS delivered_gross_profit,
              COALESCE(e.product_views, 0)           AS product_views,
              COALESCE(e.add_to_carts, 0)            AS add_to_carts,
              COALESCE(st.available, 0)              AS stock_available
            FROM public.product p
            LEFT JOIN public.category c  ON c.category_id = p.category_id
            LEFT JOIN public.brand b     ON b.brand_id = p.brand_id
            LEFT JOIN sales s            ON s.product_id = p.product_id
            LEFT JOIN events e           ON e.product_id = p.product_id
            LEFT JOIN stock st           ON st.product_id = p.product_id
            WHERE p.web_status IS NOT NULL
        $v$;
    END IF;

    IF EXISTS (SELECT 1 FROM tc_view WHERE name = 'v_low_stock') THEN
        EXECUTE $v$
            CREATE VIEW public.v_low_stock AS
            SELECT
              w.warehouse_name                AS warehouse,
              p.product_id,
              p.product_code                  AS sku,
              p.product_name,
              p.pack_label,
              sum(sb.quantity)                AS quantity,
              sum(sb.reserved_quantity)       AS reserved,
              sum(sb.available_quantity)      AS available,
              p.reorder_level
            FROM public.stock_balance sb
            JOIN public.product p    ON p.product_id = sb.product_id
            JOIN public.warehouse w  ON w.warehouse_id = sb.warehouse_id
            WHERE p.is_active
              AND p.product_type = 'Stock'
              AND p.web_status = 'active'
            GROUP BY w.warehouse_name, p.product_id, p.product_code, p.product_name, p.pack_label, p.reorder_level
            HAVING sum(sb.available_quantity) <= p.reorder_level
        $v$;
    END IF;

    IF EXISTS (SELECT 1 FROM tc_view WHERE name = 'v_expiring_stock') THEN
        EXECUTE $v$
            CREATE VIEW public.v_expiring_stock AS
            SELECT
              w.warehouse_name                           AS warehouse,
              p.product_code                             AS sku,
              p.product_name,
              p.pack_label,
              sb.batch_id,
              sb.batch_code,
              sb.expires_on,
              sb.expires_on - current_date               AS days_left,
              sb.quantity,
              round(sb.quantity * sb.average_cost, 2)    AS value_at_cost
            FROM public.stock_balance sb
            JOIN public.product p    ON p.product_id = sb.product_id
            JOIN public.warehouse w  ON w.warehouse_id = sb.warehouse_id
            WHERE sb.quantity > 0
              AND sb.expires_on IS NOT NULL
              AND sb.expires_on <= current_date + 60
        $v$;
    END IF;
END $$;

SELECT count(*) FILTER (WHERE web_status = 'active') AS active_web_products,
       count(*) FILTER (WHERE web_status = 'archived') AS archived_web_products
FROM public.product;

COMMIT;
