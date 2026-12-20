import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, act } from '@testing-library/react';
import type { BicycleRoute, RouteGeometry } from '@/types/route';

/**
 * RoutePolyline Tests - Feature 041: Bicycle Route Planning
 *
 * MapLibre GL needs WebGL, which happy-dom does not have. These tests swap
 * react-map-gl's Source/Layer/Popup for plain elements that expose the
 * props RoutePolyline passes them (layer ids and paint), and give useMap a
 * fake map that records the click handlers RoutePolyline binds. That checks
 * the component's own logic; the real drawing is covered in E2E
 * (tests/e2e/routes/route-geometry.spec.ts).
 */

type LayerHandler = (e: { lngLat?: { lng: number; lat: number } }) => void;

const { fakeMap } = vi.hoisted(() => {
  const handlers: Record<string, LayerHandler> = {};
  return {
    fakeMap: {
      handlers,
      on: vi.fn((event: string, layerId: string, fn: LayerHandler) => {
        handlers[`${event}:${layerId}`] = fn;
      }),
      off: vi.fn((event: string, layerId: string) => {
        delete handlers[`${event}:${layerId}`];
      }),
      getCanvas: () => ({ style: { cursor: '' } }),
    },
  };
});

vi.mock('react-map-gl/maplibre', () => ({
  Source: ({ id, children }: { id: string; children: React.ReactNode }) => (
    <div data-testid={`mock-source-${id}`}>{children}</div>
  ),
  Layer: ({ id, paint }: { id: string; paint?: Record<string, unknown> }) => (
    <div data-testid={`mock-layer-${id}`} data-paint={JSON.stringify(paint)} />
  ),
  Popup: ({ children }: { children: React.ReactNode }) => (
    <div data-testid="mock-popup" role="dialog">
      {children}
    </div>
  ),
  useMap: () => ({ current: fakeMap }),
}));

// Import components after the mock is set up
import RoutePolyline from './RoutePolyline';
import { RoutePolylines } from './RoutePolylines';

// Mock route geometry
const mockGeometry: RouteGeometry = {
  type: 'LineString',
  coordinates: [
    [-84.87, 35.16], // [lng, lat] - GeoJSON format
    [-84.86, 35.17],
    [-84.85, 35.18],
  ],
};

const mockRoute: BicycleRoute = {
  id: 'route-1',
  user_id: 'user-1',
  metro_area_id: null,
  name: 'Test Route',
  description: 'A test route for testing',
  color: '#3B82F6',
  start_address: null,
  start_latitude: 35.16,
  start_longitude: -84.87,
  end_address: null,
  end_latitude: 35.18,
  end_longitude: -84.85,
  route_geometry: mockGeometry,
  distance_miles: 2.5,
  estimated_time_minutes: 15,
  is_system_route: false,
  source_name: null,
  is_active: true,
  start_type: 'home',
  end_type: 'home',
  is_round_trip: true,
  last_optimized_at: null,
  created_at: '2024-01-01T00:00:00Z',
  updated_at: '2024-01-01T00:00:00Z',
};

const mockSystemRoute: BicycleRoute = {
  ...mockRoute,
  id: 'system-route-1',
  name: 'Cleveland GreenWay',
  description: 'A local trail',
  is_system_route: true,
  source_name: 'Cleveland Parks',
  color: '#10B981',
};

function paintOf(layerTestId: string): Record<string, unknown> {
  return JSON.parse(
    screen.getByTestId(layerTestId).getAttribute('data-paint') || '{}'
  );
}

beforeEach(() => {
  vi.clearAllMocks();
  for (const key of Object.keys(fakeMap.handlers)) {
    delete fakeMap.handlers[key];
  }
});

describe('RoutePolyline', () => {
  it('renders route with valid geometry', () => {
    render(<RoutePolyline route={mockRoute} />);

    expect(
      screen.getByTestId('mock-source-route-source-route-1')
    ).toBeInTheDocument();
    expect(screen.getByTestId('mock-layer-route-route-1')).toBeInTheDocument();
    // A plain user route has no glow and no dash layer
    expect(
      screen.queryByTestId('mock-layer-route-route-1-glow')
    ).not.toBeInTheDocument();
    expect(
      screen.queryByTestId('mock-layer-route-route-1-dash')
    ).not.toBeInTheDocument();
  });

  it('does not render when geometry is null', () => {
    const { container } = render(
      <RoutePolyline route={{ ...mockRoute, route_geometry: null }} />
    );

    expect(container).toBeEmptyDOMElement();
  });

  it('renders system route with different styling', () => {
    render(<RoutePolyline route={mockSystemRoute} />);

    const dash = paintOf('mock-layer-route-system-route-1-dash');
    expect(dash['line-dasharray']).toEqual([2, 1]);
  });

  it('calls onClick when route is clicked', () => {
    const onClick = vi.fn();
    render(<RoutePolyline route={mockRoute} onClick={onClick} />);

    expect(fakeMap.on).toHaveBeenCalledWith(
      'click',
      'route-route-1',
      expect.any(Function)
    );

    act(() => {
      fakeMap.handlers['click:route-route-1']({
        lngLat: { lng: -84.86, lat: 35.17 },
      });
    });

    expect(onClick).toHaveBeenCalledWith(mockRoute);
    // The click also opens the route's popup
    expect(screen.getByTestId('mock-popup')).toHaveTextContent('Test Route');
  });

  it('uses custom color when provided', () => {
    render(<RoutePolyline route={mockRoute} color="#FF0000" />);

    expect(paintOf('mock-layer-route-route-1')['line-color']).toBe('#FF0000');
  });

  it('uses custom weight when provided', () => {
    render(<RoutePolyline route={mockRoute} weight={7} />);

    expect(paintOf('mock-layer-route-route-1')['line-width']).toBe(7);
  });

  it('applies active styling when isActive is true', () => {
    const { rerender } = render(
      <RoutePolyline route={mockRoute} isActive={false} />
    );
    const inactive = paintOf('mock-layer-route-route-1');
    expect(inactive['line-width']).toBe(4);
    expect(inactive['line-opacity']).toBe(0.25);

    rerender(<RoutePolyline route={mockRoute} isActive />);
    const active = paintOf('mock-layer-route-route-1');
    expect(active['line-width']).toBe(10);
    expect(active['line-opacity']).toBe(1);
    expect(
      screen.getByTestId('mock-layer-route-route-1-glow')
    ).toBeInTheDocument();
  });
});

describe('RoutePolylines', () => {
  const routes = [mockRoute, mockSystemRoute];

  it('renders multiple routes', () => {
    render(<RoutePolylines routes={routes} />);

    expect(screen.getByTestId('mock-layer-route-route-1')).toBeInTheDocument();
    expect(
      screen.getByTestId('mock-layer-route-system-route-1')
    ).toBeInTheDocument();
  });

  it('highlights active route', () => {
    render(<RoutePolylines routes={routes} activeRouteId="system-route-1" />);

    expect(
      screen.getByTestId('mock-layer-route-system-route-1-glow')
    ).toBeInTheDocument();
    expect(
      screen.queryByTestId('mock-layer-route-route-1-glow')
    ).not.toBeInTheDocument();
    expect(paintOf('mock-layer-route-system-route-1')['line-width']).toBe(10);
    expect(paintOf('mock-layer-route-route-1')['line-width']).toBe(4);
  });

  it('filters out routes without geometry', () => {
    render(
      <RoutePolylines
        routes={[mockRoute, { ...mockSystemRoute, route_geometry: null }]}
      />
    );

    expect(screen.getByTestId('mock-layer-route-route-1')).toBeInTheDocument();
    expect(
      screen.queryByTestId('mock-layer-route-system-route-1')
    ).not.toBeInTheDocument();
  });

  // The fewer-than-2-points check lives in RoutePolylines, not RoutePolyline
  it('does not render a route whose geometry has less than 2 points', () => {
    const onePoint: RouteGeometry = {
      type: 'LineString',
      coordinates: [[-84.87, 35.16]],
    };
    render(
      <RoutePolylines
        routes={[mockRoute, { ...mockSystemRoute, route_geometry: onePoint }]}
      />
    );

    expect(screen.getByTestId('mock-layer-route-route-1')).toBeInTheDocument();
    expect(
      screen.queryByTestId('mock-layer-route-system-route-1')
    ).not.toBeInTheDocument();
  });

  it('filters system routes', () => {
    // Logic test - filter behavior can be tested without rendering
    const userRoutes = routes.filter((r) => !r.is_system_route);
    const systemRoutes = routes.filter((r) => r.is_system_route);

    expect(userRoutes).toHaveLength(1);
    expect(systemRoutes).toHaveLength(1);
    expect(userRoutes[0].name).toBe('Test Route');
    expect(systemRoutes[0].name).toBe('Cleveland GreenWay');
  });

  it('hides system routes when showSystemRoutes is false', () => {
    render(<RoutePolylines routes={routes} showSystemRoutes={false} />);

    expect(screen.getByTestId('mock-layer-route-route-1')).toBeInTheDocument();
    expect(
      screen.queryByTestId('mock-layer-route-system-route-1')
    ).not.toBeInTheDocument();
  });

  it('hides user routes when showUserRoutes is false', () => {
    render(<RoutePolylines routes={routes} showUserRoutes={false} />);

    expect(
      screen.queryByTestId('mock-layer-route-route-1')
    ).not.toBeInTheDocument();
    expect(
      screen.getByTestId('mock-layer-route-system-route-1')
    ).toBeInTheDocument();
  });
});
