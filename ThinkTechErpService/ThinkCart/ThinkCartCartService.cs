using ThinkTechErpDomain.Models.Common;
using ThinkTechErpDomain.Models.ThinkCart;
using ThinkTechErpRepository.ThinkCart;

namespace ThinkTechErpService.ThinkCart;

public interface IThinkCartCartService
{
    Task<Cart> CreateCartAsync(
        int organizationId, int? customerId, CartCreateRequest request, CancellationToken cancellationToken = default);

    /// <summary>Null when the cart doesn't exist or became an order.</summary>
    Task<Cart?> GetCartAsync(int organizationId, Guid cartId, CancellationToken cancellationToken = default);

    /// <summary>Sets a line's quantity (0 removes it; clamped to the order limits; 409 when out of stock).</summary>
    Task<Cart?> SetItemAsync(
        int organizationId, int? customerId, Guid cartId, CartLineInput input, CancellationToken cancellationToken = default);

    Task<Cart?> RemoveItemAsync(
        int organizationId, int? customerId, Guid cartId, int productId, CancellationToken cancellationToken = default);

    /// <returns>False when the cart doesn't exist or became an order.</returns>
    Task<bool> UpdateContactAsync(Guid cartId, CartContactRequest request, CancellationToken cancellationToken = default);

    /// <summary>"You may also like": frequently bought together, then related, of the cart's products.</summary>
    Task<IReadOnlyList<ProductCard>?> GetRecommendationsAsync(
        int organizationId, Guid cartId, int limit, CancellationToken cancellationToken = default);
}

public sealed class ThinkCartCartService(
    IThinkCartCartRepository carts,
    IThinkCartCatalogRepository catalog,
    IThinkCartCatalogService catalogService) : IThinkCartCartService
{
    public async Task<Cart> CreateCartAsync(
        int organizationId, int? customerId, CartCreateRequest request, CancellationToken cancellationToken = default)
    {
        // The same product twice counts once, with the quantities added up.
        var wanted = (request.Items ?? [])
            .Where(item => item.Quantity > 0)
            .GroupBy(item => item.ProductId)
            .Select(group => (ProductId: group.Key, Quantity: group.Sum(item => item.Quantity)))
            .ToList();

        var products = (await carts.GetProductsAsync(
                organizationId, wanted.Select(item => item.ProductId).ToList(), cancellationToken))
            .ToDictionary(line => line.ProductId);

        var lines = new List<ProductLine>();
        foreach (var (productId, quantity) in wanted)
        {
            if (!products.TryGetValue(productId, out var line))
                throw new BusinessRuleException($"Product {productId} isn't available.");

            line.Quantity = ThinkCartPricingEngine.ClampQuantity(line, Math.Min(quantity, ThinkCartRules.MaxCartQuantity));
            ThinkCartPricingEngine.EnsureAvailable(line, line.Quantity);
            lines.Add(line);
        }

        var cartId = await carts.CreateCartAsync(customerId, lines, cancellationToken);
        return ThinkCartPricingEngine.ToCart(cartId, lines);
    }

    public async Task<Cart?> GetCartAsync(int organizationId, Guid cartId, CancellationToken cancellationToken = default)
    {
        var cart = await carts.GetCartAsync(cartId, cancellationToken);
        if (cart is not { IsOpen: true })
            return null;

        return ThinkCartPricingEngine.ToCart(
            cart.ObjectId, await carts.GetCartLinesAsync(organizationId, cart.Id, cancellationToken));
    }

    public async Task<Cart?> SetItemAsync(
        int organizationId, int? customerId, Guid cartId, CartLineInput input, CancellationToken cancellationToken = default)
    {
        var cart = await carts.GetCartAsync(cartId, cancellationToken);
        if (cart is not { IsOpen: true })
            return null;

        if (input.Quantity <= 0)
        {
            await carts.RemoveItemAsync(cart.Id, input.ProductId, customerId, cancellationToken);
        }
        else
        {
            var line = (await carts.GetProductsAsync(organizationId, [input.ProductId], cancellationToken)).SingleOrDefault()
                       ?? throw new BusinessRuleException($"Product {input.ProductId} isn't available.");
            var quantity = ThinkCartPricingEngine.ClampQuantity(line, Math.Min(input.Quantity, ThinkCartRules.MaxCartQuantity));
            ThinkCartPricingEngine.EnsureAvailable(line, quantity);
            await carts.SetItemAsync(cart.Id, line.ProductId, quantity, line.Price, customerId, cancellationToken);
        }

        return ThinkCartPricingEngine.ToCart(
            cart.ObjectId, await carts.GetCartLinesAsync(organizationId, cart.Id, cancellationToken));
    }

    public async Task<Cart?> RemoveItemAsync(
        int organizationId, int? customerId, Guid cartId, int productId, CancellationToken cancellationToken = default)
    {
        var cart = await carts.GetCartAsync(cartId, cancellationToken);
        if (cart is not { IsOpen: true })
            return null;

        await carts.RemoveItemAsync(cart.Id, productId, customerId, cancellationToken);
        return ThinkCartPricingEngine.ToCart(
            cart.ObjectId, await carts.GetCartLinesAsync(organizationId, cart.Id, cancellationToken));
    }

    public async Task<bool> UpdateContactAsync(
        Guid cartId, CartContactRequest request, CancellationToken cancellationToken = default)
    {
        var cart = await carts.GetCartAsync(cartId, cancellationToken);
        if (cart is not { IsOpen: true })
            return false;

        // A partly typed phone is kept as typed, so the call centre still sees it.
        var phone = Clean(request.Phone);
        await carts.UpdateContactAsync(
            cart.Id, Clean(request.Name), phone is null ? null : ThinkCartRules.NormalizeMobile(phone) ?? phone,
            Clean(request.Address), cancellationToken);
        return true;
    }

    public async Task<IReadOnlyList<ProductCard>?> GetRecommendationsAsync(
        int organizationId, Guid cartId, int limit, CancellationToken cancellationToken = default)
    {
        var cart = await carts.GetCartAsync(cartId, cancellationToken);
        if (cart is not { IsOpen: true })
            return null;

        var inCart = (await carts.GetCartLinesAsync(organizationId, cart.Id, cancellationToken))
            .Select(line => line.ProductId)
            .Distinct()
            .ToList();
        var ids = await catalog.GetRelatedProductIdsAsync(
            inCart, ["frequently_bought_together", "related"], cancellationToken);
        return await catalogService.GetCardsAsync(organizationId, ids, limit, cancellationToken);
    }

    private static string? Clean(string? value) => string.IsNullOrWhiteSpace(value) ? null : value.Trim();
}
