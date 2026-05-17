import { beforeEach, describe, expect, it, vi } from 'vitest';
import measurementRepository from '../models/measurementRepository.js';
import measurementService from '../services/measurementService.js';

vi.mock('../models/measurementRepository');
vi.mock('../models/userRepository');
vi.mock('../models/exerciseRepository');
vi.mock('../models/exerciseEntry');
vi.mock('../models/sleepRepository');
vi.mock('../models/waterContainerRepository');
vi.mock('../models/activityDetailsRepository');

// Regression tests for the Health Connect / HealthKit body fat alias fix.
// Prior to the fix, mobile clients emitted `type: 'body_fat'` (see
// SparkyFitnessMobile/src/HealthMetrics.ts) but the server switch only
// matched `weight` and `body_fat_percentage`, so body fat fell through
// to the `default:` custom-category branch and ended up in
// `custom_measurements` instead of
// `check_in_measurements.body_fat_percentage`.
describe('processHealthData body fat aliasing', () => {
  const userId = 'user-123';
  const actingUserId = 'user-123';

  beforeEach(() => {
    vi.clearAllMocks();
    measurementRepository.getCustomCategories = vi.fn().mockResolvedValue([]);
    measurementRepository.createCustomCategory = vi
      .fn()
      .mockResolvedValue({ id: 'cat-new' });
    measurementRepository.upsertCustomMeasurement = vi
      .fn()
      .mockResolvedValue({ id: 'entry-1' });
    measurementRepository.upsertCheckInMeasurements = vi
      .fn()
      .mockResolvedValue({ id: 'check-in-1', body_fat_percentage: 22.5 });
  });

  it.each([
    ['Health Connect', 'body_fat', 22.5],
    ['HealthKit', 'body_fat', 18.4],
    ['Health Connect', 'BodyFat', 30.1],
    ['HealthKit', 'BodyFat', 12.7],
  ])(
    'routes %s %s into check_in_measurements.body_fat_percentage',
    async (source, type, value) => {
      const result = await measurementService.processHealthData(
        [
          {
            type,
            value,
            date: '2025-02-01',
            source,
            unit: '%',
          },
        ],
        userId,
        actingUserId
      );

      expect(result.processed).toHaveLength(1);
      expect(result.processed[0]).toMatchObject({ type, status: 'success' });

      // Must use the canonical column name. Passing the raw alias would be
      // silently filtered out by ALLOWED_CHECK_IN_COLUMNS in
      // measurementRepository.ts.
      expect(
        measurementRepository.upsertCheckInMeasurements
      ).toHaveBeenCalledWith(userId, actingUserId, '2025-02-01', {
        body_fat_percentage: value,
      });

      // Must NOT create / use a custom category.
      expect(measurementRepository.getCustomCategories).not.toHaveBeenCalled();
      expect(measurementRepository.createCustomCategory).not.toHaveBeenCalled();
      expect(
        measurementRepository.upsertCustomMeasurement
      ).not.toHaveBeenCalled();
    }
  );

  it('still routes the canonical body_fat_percentage type unchanged', async () => {
    await measurementService.processHealthData(
      [
        {
          type: 'body_fat_percentage',
          value: 19.8,
          date: '2025-02-01',
          source: 'Health Connect',
        },
      ],
      userId,
      actingUserId
    );

    expect(
      measurementRepository.upsertCheckInMeasurements
    ).toHaveBeenCalledWith(userId, actingUserId, '2025-02-01', {
      body_fat_percentage: 19.8,
    });
    expect(measurementRepository.createCustomCategory).not.toHaveBeenCalled();
  });

  it.each([
    ['body_fat', 0],
    ['body_fat', -5],
    ['BodyFat', 0],
  ])(
    'rejects %s with non-positive value (%s) and does not write anything',
    async (type, value) => {
      await expect(
        measurementService.processHealthData(
          [
            {
              type,
              value,
              date: '2025-02-01',
              source: 'Health Connect',
              unit: '%',
            },
          ],
          userId,
          actingUserId
        )
      ).rejects.toThrow(
        `Invalid value for ${type}. Must be a positive number.`
      );

      expect(
        measurementRepository.upsertCheckInMeasurements
      ).not.toHaveBeenCalled();
      expect(
        measurementRepository.upsertCustomMeasurement
      ).not.toHaveBeenCalled();
      expect(measurementRepository.createCustomCategory).not.toHaveBeenCalled();
    }
  );

  it('does NOT alias the camelCase `bodyFat` form (still falls to custom)', async () => {
    // Documents the deliberate scope of the alias set: no current client
    // emits camelCase, so this remains the default custom-category path.
    // If a future client introduces `bodyFat`, this test should be updated
    // alongside an explicit alias addition.
    await measurementService.processHealthData(
      [
        {
          type: 'bodyFat',
          value: 22.5,
          date: '2025-02-01',
          source: 'Health Connect',
          unit: '%',
        },
      ],
      userId,
      actingUserId
    );

    expect(
      measurementRepository.upsertCheckInMeasurements
    ).not.toHaveBeenCalled();
    expect(measurementRepository.createCustomCategory).toHaveBeenCalledTimes(1);
  });
});
