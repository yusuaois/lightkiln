/* Camera channel of Windows (WPD with the MTP driver of the system). Needs neither another driver
 * nor administrator rights. */
#include "wpd.h"

#include <wrl/client.h>

#include <algorithm>
#include <cwchar>
#include <deque>
#include <string>
#include <vector>

#include <gphoto2/gphoto2-port-log.h>
#include <gphoto2/gphoto2-port-result.h>
#include <gphoto2/gphoto2-result.h>

#include "channel.h"

using Microsoft::WRL::ComPtr;

/* Events: the system reports them on its own thread, which only puts them into the queue. */

static const size_t max_events = 1024;
static const uint16_t ptp_object_added = 0x4002;

static SRWLOCK lock = SRWLOCK_INIT;
static CONDITION_VARIABLE changed = CONDITION_VARIABLE_INIT;
static std::deque<channel_message> events;
static bool lost, news;     /* news: something happened since the last channel_wait. */
static bool taken, dropped; /* taken: an event was taken since the last drop. dropped: the queue was full. */

static void
change (void (*what) (const channel_message *), const channel_message *message = nullptr)
{
	AcquireSRWLockExclusive (&lock);
	what (message);
	news = true;
	ReleaseSRWLockExclusive (&lock);
	WakeAllConditionVariable (&changed);
}

static void
push (const channel_message *message)
{
	/* Does not count for brands that are polled, which never read this queue. */
	if (events.size () == max_events) {
		events.pop_front ();
		dropped |= taken;
		taken = false;
	}
	events.push_back (*message);
}

static void
read_params (IPortableDeviceValues *values, const PROPERTYKEY &key, channel_message &message)
{
	ComPtr<IPortableDevicePropVariantCollection> params;
	DWORD count = 0;

	message.count = 0;
	if (FAILED (values->GetIPortableDevicePropVariantCollectionValue (key, &params)) || !params)
		return;
	params->GetCount (&count);
	for (DWORD i = 0; i < count && i < 5; i++) {
		PROPVARIANT value;
		PropVariantInit (&value);
		if (SUCCEEDED (params->GetAt (i, &value)))
			message.params[message.count++] = value.ulVal;
		PropVariantClear (&value);
	}
}

class Callback : public IPortableDeviceEventCallback {
	HRESULT STDMETHODCALLTYPE QueryInterface (REFIID iid, void **object) override
	{
		if (iid != IID_IUnknown && iid != iid_callback) {
			*object = nullptr;
			return E_NOINTERFACE;
		}
		*object = this;
		return S_OK;
	}
	/* a single static object */
	ULONG STDMETHODCALLTYPE AddRef () override { return 2; }
	ULONG STDMETHODCALLTYPE Release () override { return 1; }

	HRESULT STDMETHODCALLTYPE OnEvent (IPortableDeviceValues *values) override
	{
		GUID id = {}, vendor;
		channel_message message = {};

		values->GetGuidValue (event_id, &id);
		vendor = id;
		vendor.Data1 = 0;
		if (vendor == event_vendor) {
			/* The event code is in the upper 16 bits. */
			message.code = id.Data1 >> 16;
			read_params (values, event_params, message);
			change (push, &message);
		} else if (id == event_object_added) {
			/* The system consumes the standard "object added" event and sends this one instead. The name is an o
 * followed by the handle in hex. */
			LPWSTR object = nullptr;
			if (SUCCEEDED (values->GetStringValue (object_id, &object)) && object && object[0] == L'o') {
				message = { ptp_object_added, 1, { wcstoul (object + 1, nullptr, 16) } };
				change (push, &message);
			}
			CoTaskMemFree (object);
		} else if (id == event_device_removed) {
			change ([] (const channel_message *) { lost = true; });
		}
		return S_OK;
	}
};

int
channel_event (struct channel_message *event)
{
	int found;

	AcquireSRWLockExclusive (&lock);
	taken = true;
	found = !events.empty ();
	if (found) {
		*event = events.front ();
		events.pop_front ();
	}
	ReleaseSRWLockExclusive (&lock);
	return found;
}

int
channel_dropped (void)
{
	int result;

	AcquireSRWLockExclusive (&lock);
	result = dropped;
	dropped = false;
	ReleaseSRWLockExclusive (&lock);
	return result;
}

void
channel_wait (int milliseconds)
{
	AcquireSRWLockExclusive (&lock);
	if (!news)
		SleepConditionVariableSRW (&changed, &lock, milliseconds, 0);
	news = false;
	ReleaseSRWLockExclusive (&lock);
}

void channel_wake (void) { change ([] (const channel_message *) {}); }
int channel_lost (void) { return lost; }

/* ---- List of cameras ---- */

static ComPtr<IPortableDeviceManager> manager;

struct Device {
	std::wstring id;
	channel_camera camera;
};

static HRESULT
start (void)
{
	if (manager)
		return manager->RefreshDeviceList ();
	CoInitializeEx (nullptr, COINIT_MULTITHREADED);
	return CoCreateInstance (clsid_manager, nullptr, CLSCTX_INPROC_SERVER, iid_manager, (void **) manager.GetAddressOf ());
}

static HRESULT
list_devices (std::vector<Device> &devices)
{
	DWORD count = 0;
	HRESULT hr = start ();

	if (SUCCEEDED (hr))
		hr = manager->GetDevices (nullptr, &count);
	if (FAILED (hr) || !count)
		return hr;
	std::vector<LPWSTR> ids (count);
	hr = manager->GetDevices (ids.data (), &count);
	for (DWORD i = 0; SUCCEEDED (hr) && i < count; i++) {
		Device device = { ids[i], {} };
		CoTaskMemFree (ids[i]);
		std::wstring lower = device.id;
		for (auto &c : lower)
			c = towlower (c);
		size_t vendor = lower.find (L"vid_"), product = lower.find (L"pid_");
		if (vendor == lower.npos || product == lower.npos)
			continue;
		device.camera.vendor = wcstoul (lower.c_str () + vendor + 4, nullptr, 16);
		device.camera.product = wcstoul (lower.c_str () + product + 4, nullptr, 16);

		WCHAR name[128] = L"";
		DWORD size = 128;
		if (FAILED (manager->GetDeviceFriendlyName (device.id.c_str (), name, &size)) || !name[0]) {
			size = 128;
			manager->GetDeviceDescription (device.id.c_str (), name, &size);
		}
		if (!WideCharToMultiByte (CP_UTF8, 0, name, -1, device.camera.name, sizeof (device.camera.name), nullptr, nullptr))
			device.camera.name[0] = 0;
		devices.push_back (device);
	}
	/* Keeps the order of several cameras of a model independent of the order of the system. */
	std::sort (devices.begin (), devices.end (), [] (const Device &a, const Device &b) { return a.id < b.id; });
	for (auto &device : devices) {
		int before = 0;
		for (auto &other : devices)
			before += other.id < device.id && other.camera.vendor == device.camera.vendor &&
				  other.camera.product == device.camera.product;
		int length = snprintf (device.camera.port, sizeof (device.camera.port), "usb:%04x,%04x",
				       device.camera.vendor, device.camera.product);
		if (before)
			snprintf (device.camera.port + length, sizeof (device.camera.port) - length, ",%d", before);
	}
	return hr;
}

int
channel_list (struct channel_camera *cameras, int max)
{
	std::vector<Device> devices;
	HRESULT hr = list_devices (devices);

	if (FAILED (hr)) {
		GP_LOG_E ("no portable devices: %08lx", hr);
		return GP_ERROR_LIBRARY;
	}
	for (int i = 0; i < max && i < (int) devices.size (); i++)
		cameras[i] = devices[i].camera;
	return devices.size ();
}

/* ---- Open and close ---- */

static ComPtr<IPortableDevice> device;
static std::string device_port;
static Callback callback;
static LPWSTR cookie;

void
channel_close (void)
{
	if (cookie)
		device->Unadvise (cookie);
	CoTaskMemFree (cookie);
	cookie = nullptr;
	if (device)
		device->Close ();
	device.Reset ();
	change ([] (const channel_message *) { events.clear (); lost = taken = dropped = false; });
}

int
channel_open (const char *port)
{
	std::vector<Device> devices;
	ComPtr<IPortableDeviceValues> values;
	HRESULT hr = list_devices (devices);
	auto found = std::find_if (devices.begin (), devices.end (),
				   [port] (const Device &each) { return !strcmp (each.camera.port, port); });

	channel_close ();
	if (FAILED (hr))
		return GP_ERROR_LIBRARY;
	if (found == devices.end ())
		return GP_ERROR_IO_USB_FIND;
	hr = CoCreateInstance (clsid_values, nullptr, CLSCTX_INPROC_SERVER, iid_values, (void **) values.GetAddressOf ());
	if (SUCCEEDED (hr))
		hr = CoCreateInstance (clsid_device, nullptr, CLSCTX_INPROC_SERVER, iid_device, (void **) device.GetAddressOf ());
	if (SUCCEEDED (hr)) {
		values->SetStringValue (client_name, L"Lightkiln");
		values->SetUnsignedIntegerValue (client_major, 1);
		values->SetUnsignedIntegerValue (client_minor, 0);
		values->SetUnsignedIntegerValue (client_revision, 0);
		values->SetUnsignedIntegerValue (client_security, SECURITY_IMPERSONATION);
		hr = device->Open (found->id.c_str (), values.Get ());
	}
	if (SUCCEEDED (hr))
		hr = device->Advise (0, &callback, nullptr, &cookie);
	gp_log (SUCCEEDED (hr) ? GP_LOG_DEBUG : GP_LOG_ERROR, "channel_open", "%s: %08lx", port, hr);
	if (SUCCEEDED (hr)) {
		device_port = port;
		return GP_OK;
	}
	channel_close ();
	return hr == HRESULT_FROM_WIN32 (ERROR_SHARING_VIOLATION) || hr == E_ACCESSDENIED ? GP_ERROR_IO_USB_CLAIM : GP_ERROR_IO_INIT;
}

/* ---- Commands ---- */

static ComPtr<IPortableDeviceValues>
new_request (DWORD id)
{
	ComPtr<IPortableDeviceValues> request;

	CoCreateInstance (clsid_values, nullptr, CLSCTX_INPROC_SERVER, iid_values, (void **) request.GetAddressOf ());
	request->SetGuidValue (command_category, mtp);
	request->SetUnsignedIntegerValue (command_id, id);
	return request;
}

static HRESULT
send (const ComPtr<IPortableDeviceValues> &request, ComPtr<IPortableDeviceValues> &answer)
{
	/* The system talks to the camera too and then answers "busy". */
	for (int tries = 0;; tries++) {
		HRESULT hr = device->SendCommand (0, request.Get (), answer.ReleaseAndGetAddressOf ()), inner = S_OK;
		if (SUCCEEDED (hr) && SUCCEEDED (answer->GetErrorValue (command_result, &inner)) && FAILED (inner))
			hr = inner;
		if (hr != HRESULT_FROM_WIN32 (ERROR_BUSY) || tries == 100)
			return hr;
		Sleep (20);
	}
}

static HRESULT
read_data (LPCWSTR context, ULONG total, ULONG block, channel_sink sink, void *sink_context)
{
	std::vector<BYTE> room (block);

	for (ULONG done = 0; done < total;) {
		ULONG want = std::min (block, total - done);
		auto request = new_request (MTP_READ_DATA);
		ComPtr<IPortableDeviceValues> answer;
		BYTE *data = nullptr;
		DWORD size = 0;

		request->SetStringValue (transfer_context, context);
		request->SetBufferValue (transfer_data, room.data (), want);
		request->SetUnsignedIntegerValue (transfer_to_read, want);
		HRESULT hr = send (request, answer);
		if (SUCCEEDED (hr))
			hr = answer->GetBufferValue (transfer_data, &data, &size);
		if (SUCCEEDED (hr))
			sink (sink_context, data, size);
		CoTaskMemFree (data);
		if (FAILED (hr) || !size)
			return hr;
		done += size;
	}
	return S_OK;
}

static HRESULT
write_data (LPCWSTR context, const uint8_t *data, size_t size)
{
	auto request = new_request (MTP_WRITE_DATA);
	ComPtr<IPortableDeviceValues> answer;

	request->SetStringValue (transfer_context, context);
	request->SetUnsignedIntegerValue (transfer_to_write, size);
	request->SetBufferValue (transfer_data, (BYTE *) data, size);
	return send (request, answer);
}

static HRESULT
run (const struct channel_message *command, enum channel_direction direction, const uint8_t *data, size_t size,
     channel_sink sink, void *sink_context, struct channel_message *reply)
{
	auto request = new_request (direction == CHANNEL_READ ? MTP_DATA_TO_READ :
				    direction == CHANNEL_WRITE ? MTP_DATA_TO_WRITE : MTP_NO_DATA);
	ComPtr<IPortableDeviceValues> answer;
	ComPtr<IPortableDevicePropVariantCollection> params;
	HRESULT hr = CoCreateInstance (clsid_params, nullptr, CLSCTX_INPROC_SERVER, iid_params, (void **) params.GetAddressOf ());

	if (FAILED (hr))
		return hr;
	for (int i = 0; i < command->count; i++) {
		PROPVARIANT value;
		PropVariantInit (&value);
		value.vt = VT_UI4;
		value.ulVal = command->params[i];
		params->Add (&value);
	}
	request->SetUnsignedIntegerValue (operation_code, command->code);
	request->SetIPortableDevicePropVariantCollectionValue (operation_params, params.Get ());
	if (direction == CHANNEL_WRITE)
		request->SetUnsignedLargeIntegerValue (transfer_total, size);
	hr = send (request, answer);
	if (SUCCEEDED (hr) && direction != CHANNEL_NO_DATA) {
		LPWSTR context = nullptr;
		ULONG total = 0, block = 0;

		hr = answer->GetStringValue (transfer_context, &context);
		if (FAILED (hr))
			return hr;
		if (direction == CHANNEL_WRITE) {
			hr = write_data (context, data, size);
		} else {
			answer->GetUnsignedIntegerValue (transfer_total, &total);
			if (FAILED (answer->GetUnsignedIntegerValue (transfer_best_size, &block)) || !block)
				block = 1 << 18;
			hr = read_data (context, total, block, sink, sink_context);
		}
		/* End the transfer also after an error, or no later command can be sent. */
		request = new_request (MTP_END_TRANSFER);
		request->SetStringValue (transfer_context, context);
		CoTaskMemFree (context);
		HRESULT ended = send (request, answer);
		if (SUCCEEDED (hr))
			hr = ended;
	}
	if (SUCCEEDED (hr)) {
		ULONG code = 0;
		hr = answer->GetUnsignedIntegerValue (response_code, &code);
		reply->code = code;
		read_params (answer.Get (), response_params, *reply);
	}
	return hr;
}

static bool
is_connected (void)
{
	std::vector<Device> devices;

	return FAILED (list_devices (devices)) ||
	       std::any_of (devices.begin (), devices.end (), [] (const Device &each) { return device_port == each.camera.port; });
}

int
channel_run (const struct channel_message *command, enum channel_direction direction,
	     const uint8_t *data, size_t size,
	     channel_sink sink, void *context,
	     struct channel_message *reply)
{
	HRESULT hr;

	*reply = {};
	if (lost || !device)
		return GP_ERROR_IO_USB_FIND;
	hr = run (command, direction, data, size, sink, context, reply);
	if (SUCCEEDED (hr))
		return GP_OK;
	GP_LOG_E ("%04x: %08lx", command->code, hr);
	/* After unplugging, commands fail first. The system reports the loss a little later. */
	for (int i = 0; i < 10 && !lost; i++) {
		if (!is_connected ())
			change ([] (const channel_message *) { lost = true; });
		else
			Sleep (50);
	}
	return lost ? GP_ERROR_IO_USB_FIND : GP_ERROR_IO;
}
