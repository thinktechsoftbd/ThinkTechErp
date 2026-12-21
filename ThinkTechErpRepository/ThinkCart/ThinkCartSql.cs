namespace ThinkTechErpRepository.ThinkCart;

/// <summary>
/// SQL shared by the ThinkCart repositories. Every sellable ERP product is its own web product: alias p is
/// that product (with its web columns: slug, web_status, pack_label, weight_g, order limits, ...).
/// Every fragment filters the ERP tables by @Org; the e-commerce tables carry no organization.
/// </summary>
internal static class ThinkCartSql
{
    /// <summary>
    /// cp: the live campaign price of the product, the lowest of the active campaigns running now whose
    /// stock limit (units sold at that price on orders not cancelled) isn't reached.
    /// </summary>
    public const string CampaignLateral = """
        LEFT JOIN LATERAL (
            SELECT ci.sale_price, ci.campaign_id, ci.max_qty_per_order
            FROM public.campaign_item ci
            JOIN public.campaign c ON c.id = ci.campaign_id
            WHERE ci.product_id = p.product_id
              AND c.is_active
              AND now() BETWEEN c.starts_at AND c.ends_at
              AND (ci.stock_limit IS NULL OR ci.stock_limit > (
                    SELECT coalesce(sum(oi.quantity), 0)
                    FROM public.ecom_order_item oi
                    JOIN public.ecom_order o ON o.id = oi.order_id
                    WHERE oi.campaign_id = ci.campaign_id
                      AND oi.product_id = ci.product_id
                      AND o.status <> 'cancelled'))
            ORDER BY ci.sale_price, c.id
            LIMIT 1) cp ON true
        """;

    /// <summary>st: Σ available_quantity of the product in the organization, and its average cost.</summary>
    public const string StockLateral = """
        LEFT JOIN LATERAL (
            SELECT sum(sb.available_quantity) AS available,
                   sum(sb.quantity * sb.average_cost) FILTER (WHERE sb.quantity > 0)
                       / nullif(sum(sb.quantity) FILTER (WHERE sb.quantity > 0), 0) AS average_cost
            FROM public.stock_balance sb
            WHERE sb.organization_id = @Org AND sb.product_id = p.product_id) st ON true
        """;

    /// <summary>Joins after "p" (already filtered by @Org): the live campaign price and the stock.</summary>
    public const string PriceJoins = $"""
        {CampaignLateral}
        {StockLateral}
        """;

    /// <summary>On sale on the website: an active ERP product with an active web status and a slug.</summary>
    public const string Visible = "(p.web_status = 'active' AND p.is_active AND p.slug IS NOT NULL)";

    /// <summary>The product's main picture: the primary gallery picture first, then its ERP picture.</summary>
    public const string MainImage = """
        coalesce(
            (SELECT pi.url FROM public.product_image pi
             WHERE pi.product_id = p.product_id
             ORDER BY pi.is_primary DESC, pi.sort_order, pi.id
             LIMIT 1),
            p.image_url)
        """;

    /// <summary>ProductLine columns (needs "p" and PriceJoins).</summary>
    public const string ProductLineColumns = $"""
        p.product_id AS ProductId,
        p.slug AS Slug,
        p.product_name AS Name,
        p.pack_label AS PackLabel,
        p.product_code AS Sku,
        p.pack_size AS PackSize,
        p.pack_unit AS PackUnit,
        p.weight_g AS WeightG,
        round(p.sale_price, 2) AS ListPrice,
        coalesce(cp.sale_price, round(p.sale_price, 2)) AS Price,
        cp.campaign_id AS CampaignId,
        coalesce(p.compare_at_price, round(p.mrp, 2)) AS CompareAtRaw,
        coalesce(st.available, 0) AS AvailableQuantity,
        p.allow_backorder AS AllowBackorder,
        p.product_type AS ProductType,
        p.min_order_qty AS MinOrderQty,
        least(p.max_order_qty, cp.max_qty_per_order) AS MaxOrderQty,
        {Visible} AS IsVisible,
        p.category_id AS CategoryId,
        round(coalesce(st.average_cost, p.last_purchase_cost), 2) AS UnitCost,
        {MainImage} AS ImageUrl
        """;

    /// <summary>Orders count as booked unless cancelled.</summary>
    public const string BookedOrder = "o.status <> 'cancelled'";
}
