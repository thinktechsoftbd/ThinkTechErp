using ThinkTechErpDomain.Models.ThinkCart;

namespace ThinkTechErpRepository.ThinkCart;

/// <summary>Carts (cart, cart_item) and the products they hold, priced now for one organization.</summary>
public interface IThinkCartCartRepository
{
    /// <summary>The cart with this object_id, whatever its status; null when there is none.</summary>
    Task<CartHeader?> GetCartAsync(Guid cartId, CancellationToken cancellationToken = default);

    /// <summary>The cart's lines with their quantity, priced now; products of other organizations are left out.</summary>
    Task<IReadOnlyList<ProductLine>> GetCartLinesAsync(
        int organizationId, long cartId, CancellationToken cancellationToken = default);

    /// <summary>These products of the organization, priced now (visible or not; IsVisible says).</summary>
    Task<IReadOnlyList<ProductLine>> GetProductsAsync(
        int organizationId, IReadOnlyList<int> productIds, CancellationToken cancellationToken = default);

    /// <summary>Creates an active cart with these lines (quantity and the price shown now).</summary>
    Task<Guid> CreateCartAsync(
        int? customerId, IReadOnlyList<ProductLine> lines, CancellationToken cancellationToken = default);

    /// <summary>Sets a line's quantity and price shown (inserting it when new); keeps the cart active.</summary>
    Task SetItemAsync(
        long cartId, int productId, int quantity, decimal unitPrice, int? customerId,
        CancellationToken cancellationToken = default);

    Task RemoveItemAsync(long cartId, int productId, int? customerId, CancellationToken cancellationToken = default);

    /// <summary>Incomplete-order capture: stores the values given and checkout_started_at the first time.</summary>
    Task UpdateContactAsync(
        long cartId, string? name, string? phone, string? address, CancellationToken cancellationToken = default);
}

public sealed class CartHeader
{
    public long Id { get; set; }
    public Guid ObjectId { get; set; }
    public string Status { get; set; } = string.Empty;
    public int? CustomerId { get; set; }

    /// <summary>Carts that became an order (converted) or were merged into another are gone for the storefront.</summary>
    public bool IsOpen => Status is "active" or "abandoned";
}
