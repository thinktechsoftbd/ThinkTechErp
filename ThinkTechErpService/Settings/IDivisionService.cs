using ThinkTechErpDomain.Models.Security;
using ThinkTechErpDomain.Models.Settings;

namespace ThinkTechErpService.Settings;

public interface IDivisionService
{
    /// <summary>A page of divisions. <paramref name="sort"/> is name, districts, status or updated (default: by name).</summary>
    Task<PagedResult<Division>> GetDivisionsAsync(
        string? search, bool? isActive, string? sort, bool descending, int limit, int offset, CancellationToken cancellationToken = default);
    Task<Division?> GetDivisionAsync(short divisionId, CancellationToken cancellationToken = default);
    Task<Division> CreateDivisionAsync(DivisionUpsertRequest request, int userId, CancellationToken cancellationToken = default);
    Task<Division?> UpdateDivisionAsync(
        short divisionId, DivisionUpsertRequest request, int userId, CancellationToken cancellationToken = default);
    Task<DeleteOutcome> DeleteDivisionAsync(short divisionId, CancellationToken cancellationToken = default);
}
