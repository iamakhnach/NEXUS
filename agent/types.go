package main

// Типы повторяют Codable-модели приложения (MetricSnapshot, SystemInfo): приложение
// декодирует JSON агента напрямую. Отсутствие значения — nil/«нет ключа», а не ноль.

type CPUMetrics struct {
	Usage           *float64  `json:"usage,omitempty"`
	User            *float64  `json:"user,omitempty"`
	System          *float64  `json:"system,omitempty"`
	IOWait          *float64  `json:"iowait,omitempty"`
	Steal           *float64  `json:"steal,omitempty"`
	Idle            *float64  `json:"idle,omitempty"`
	PerCore         []float64 `json:"perCore"`
	Load1           *float64  `json:"load1,omitempty"`
	Load5           *float64  `json:"load5,omitempty"`
	Load15          *float64  `json:"load15,omitempty"`
	FrequencyMHz    *float64  `json:"frequencyMHz,omitempty"`
	MaxFrequencyMHz *float64  `json:"maxFrequencyMHz,omitempty"`
}

type MemoryMetrics struct {
	Total     uint64 `json:"total"`
	Free      uint64 `json:"free"`
	Available uint64 `json:"available"`
	Buffers   uint64 `json:"buffers"`
	Cached    uint64 `json:"cached"`
	SwapTotal uint64 `json:"swapTotal"`
	SwapFree  uint64 `json:"swapFree"`
}

type InterfaceRate struct {
	Name      string   `json:"name"`
	RxRate    *float64 `json:"rxRate,omitempty"`
	TxRate    *float64 `json:"txRate,omitempty"`
	RxBytes   uint64   `json:"rxBytes"`
	TxBytes   uint64   `json:"txBytes"`
	RxErrors  uint64   `json:"rxErrors"`
	TxErrors  uint64   `json:"txErrors"`
	RxDropped uint64   `json:"rxDropped"`
	TxDropped uint64   `json:"txDropped"`
}

type NetworkMetrics struct {
	RxRate                 *float64        `json:"rxRate,omitempty"`
	TxRate                 *float64        `json:"txRate,omitempty"`
	RxTotal                uint64          `json:"rxTotal"`
	TxTotal                uint64          `json:"txTotal"`
	Interfaces             []InterfaceRate `json:"interfaces"`
	EstablishedConnections *int            `json:"establishedConnections,omitempty"`
	ListeningSockets       *int            `json:"listeningSockets,omitempty"`
}

type FilesystemUsage struct {
	Device         string  `json:"device"`
	MountPoint     string  `json:"mountPoint"`
	Type           *string `json:"type,omitempty"`
	TotalBytes     uint64  `json:"totalBytes"`
	UsedBytes      uint64  `json:"usedBytes"`
	AvailableBytes uint64  `json:"availableBytes"`
}

type DiskMetrics struct {
	Filesystems []FilesystemUsage `json:"filesystems"`
	ReadRate    *float64          `json:"readRate,omitempty"`
	WriteRate   *float64          `json:"writeRate,omitempty"`
	IOPS        *float64          `json:"iops,omitempty"`
}

type GPUMetrics struct {
	Index           int      `json:"index"`
	Vendor          string   `json:"vendor"`
	Name            string   `json:"name"`
	Utilization     *float64 `json:"utilization,omitempty"`
	VRAMUsed        *uint64  `json:"vramUsed,omitempty"`
	VRAMTotal       *uint64  `json:"vramTotal,omitempty"`
	Temperature     *float64 `json:"temperature,omitempty"`
	PowerWatts      *float64 `json:"powerWatts,omitempty"`
	PowerLimitWatts *float64 `json:"powerLimitWatts,omitempty"`
	ClockMHz        *float64 `json:"clockMHz,omitempty"`
	MemoryClockMHz  *float64 `json:"memoryClockMHz,omitempty"`
}

type TemperatureReading struct {
	Label   string  `json:"label"`
	Celsius float64 `json:"celsius"`
	Group   string  `json:"group"`
}

type ProcessEntry struct {
	PID            int     `json:"pid"`
	User           string  `json:"user"`
	CPU            float64 `json:"cpu"`
	Memory         float64 `json:"memory"`
	RSSBytes       uint64  `json:"rssBytes"`
	ElapsedSeconds *int    `json:"elapsedSeconds,omitempty"`
	State          string  `json:"state"`
	Command        string  `json:"command"`
}

type NetworkInterfaceInfo struct {
	Name      string   `json:"name"`
	State     *string  `json:"state,omitempty"`
	MAC       *string  `json:"mac,omitempty"`
	SpeedMbps *int     `json:"speedMbps,omitempty"`
	MTU       *int     `json:"mtu,omitempty"`
	Addresses []string `json:"addresses"`
}

// Snapshot — MetricSnapshot приложения. Указатели на срезы: nil = «неизвестно» (ключ
// отсутствует), пустой срез = «опрос завершён, ничего нет» (в JSON «[]»).
type Snapshot struct {
	Timestamp    string                  `json:"timestamp"`
	Uptime       *float64                `json:"uptime,omitempty"`
	CPU          *CPUMetrics             `json:"cpu,omitempty"`
	Memory       *MemoryMetrics          `json:"memory,omitempty"`
	Network      *NetworkMetrics         `json:"network,omitempty"`
	Disk         *DiskMetrics            `json:"disk,omitempty"`
	GPUs         *[]GPUMetrics           `json:"gpus,omitempty"`
	GPUNote      *string                 `json:"gpuNote,omitempty"`
	Temperatures *[]TemperatureReading   `json:"temperatures,omitempty"`
	TopCPU       *[]ProcessEntry         `json:"topCPU,omitempty"`
	TopMemory    *[]ProcessEntry         `json:"topMemory,omitempty"`
	Interfaces   *[]NetworkInterfaceInfo `json:"interfaces,omitempty"`

	// Производные значения для хранения (в JSON снимка не попадают).
	derived map[string]float64
}

type SystemInfo struct {
	OS            string                 `json:"os"`
	Kernel        *string                `json:"kernel,omitempty"`
	Architecture  *string                `json:"architecture,omitempty"`
	Hostname      *string                `json:"hostname,omitempty"`
	Distribution  *string                `json:"distribution,omitempty"`
	CPUModel      *string                `json:"cpuModel,omitempty"`
	LogicalCPUs   *int                   `json:"logicalCPUs,omitempty"`
	PhysicalCores *int                   `json:"physicalCores,omitempty"`
	Addresses     []string               `json:"addresses"`
	HasSystemd    bool                   `json:"hasSystemd"`
	IsRoot        *bool                  `json:"isRoot,omitempty"`
	Tools         []string               `json:"tools"`
	Interfaces    []NetworkInterfaceInfo `json:"interfaces"`
}

func fp(v float64) *float64 { return &v }
func ip(v int) *int         { return &v }
func sp(v string) *string   { return &v }
func up(v uint64) *uint64   { return &v }
