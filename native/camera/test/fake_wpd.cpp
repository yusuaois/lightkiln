/* Fake WPD: presents fake_camera.c as the camera channel of the system, to test src/channel_wpd.cpp.
 * When compiling fake_camera.c and this file, channel_xxx is renamed to fake_xxx. */
#include "../src/wpd.h"

#include <pthread.h>
#include <wrl/client.h>

#include <algorithm>
#include <cstdio>
#include <map>
#include <string>
#include <vector>

#include "channel.h"

using Microsoft::WRL::ComPtr;
using Bytes = std::vector<BYTE>;

#define UNUSED(...) HRESULT STDMETHODCALLTYPE __VA_ARGS__ override { return E_NOTIMPL; }

template <class Interface>
class Object : public Interface {
	LONG references = 1;

public:
	virtual ~Object () {}
	HRESULT STDMETHODCALLTYPE QueryInterface (REFIID, void **object) override { AddRef (); *object = this; return S_OK; }
	ULONG STDMETHODCALLTYPE AddRef () override { return InterlockedIncrement (&references); }
	ULONG STDMETHODCALLTYPE Release () override
	{
		LONG left = InterlockedDecrement (&references);
		if (!left)
			delete this;
		return left;
	}
};

static LPWSTR
copy (const std::wstring &text)
{
	LPWSTR out = (LPWSTR) CoTaskMemAlloc ((text.size () + 1) * sizeof (WCHAR));
	wcscpy (out, text.c_str ());
	return out;
}

/* A list of numbers. */

class Collection : public Object<IPortableDevicePropVariantCollection> {
	std::vector<ULONG> values;

public:
	HRESULT STDMETHODCALLTYPE GetCount (DWORD *count) override { *count = values.size (); return S_OK; }
	HRESULT STDMETHODCALLTYPE GetAt (DWORD i, PROPVARIANT *value) override { value->vt = VT_UI4; value->ulVal = values.at (i); return S_OK; }
	HRESULT STDMETHODCALLTYPE Add (const PROPVARIANT *value) override
	{
		if (value->vt != VT_UI4)
			return E_INVALIDARG;
		values.push_back (value->ulVal);
		return S_OK;
	}
	UNUSED (GetType (VARTYPE *))
	UNUSED (ChangeType (VARTYPE))
	UNUSED (Clear ())
	UNUSED (RemoveAt (DWORD))
};

static ComPtr<Collection>
new_collection (const channel_message &message)
{
	ComPtr<Collection> collection;
	collection.Attach (new Collection);
	for (int i = 0; i < message.count; i++) {
		PROPVARIANT value;
		value.vt = VT_UI4;
		value.ulVal = message.params[i];
		collection->Add (&value);
	}
	return collection;
}

/* A set of named values. Like the real one, returns an error when a value is read as another type than
 * it was stored. */

struct Less {
	bool operator() (const PROPERTYKEY &a, const PROPERTYKEY &b) const { return memcmp (&a, &b, sizeof (a)) < 0; }
};
template <class T> using Map = std::map<PROPERTYKEY, T, Less>;

static const HRESULT not_found = HRESULT_FROM_WIN32 (ERROR_NOT_FOUND);

class Values : public Object<IPortableDeviceValues> {
	Map<std::wstring> strings;
	Map<ULONG> numbers;
	Map<ULONGLONG> large;
	Map<HRESULT> errors;
	Map<GUID> guids;
	Map<Bytes> buffers;
	Map<ComPtr<IPortableDevicePropVariantCollection>> collections;

	template <class T, class To>
	static HRESULT get (Map<T> &map, REFPROPERTYKEY key, To put)
	{
		auto found = map.find (key);
		if (found == map.end ())
			return not_found;
		put (found->second);
		return S_OK;
	}

public:
	HRESULT STDMETHODCALLTYPE SetStringValue (REFPROPERTYKEY key, LPCWSTR value) override { strings[key] = value; return S_OK; }
	HRESULT STDMETHODCALLTYPE GetStringValue (REFPROPERTYKEY key, LPWSTR *value) override { return get (strings, key, [=] (auto &v) { *value = copy (v); }); }
	HRESULT STDMETHODCALLTYPE SetUnsignedIntegerValue (REFPROPERTYKEY key, ULONG value) override { numbers[key] = value; return S_OK; }
	HRESULT STDMETHODCALLTYPE GetUnsignedIntegerValue (REFPROPERTYKEY key, ULONG *value) override { return get (numbers, key, [=] (auto &v) { *value = v; }); }
	HRESULT STDMETHODCALLTYPE SetUnsignedLargeIntegerValue (REFPROPERTYKEY key, ULONGLONG value) override { large[key] = value; return S_OK; }
	HRESULT STDMETHODCALLTYPE GetUnsignedLargeIntegerValue (REFPROPERTYKEY key, ULONGLONG *value) override { return get (large, key, [=] (auto &v) { *value = v; }); }
	HRESULT STDMETHODCALLTYPE SetErrorValue (REFPROPERTYKEY key, HRESULT value) override { errors[key] = value; return S_OK; }
	HRESULT STDMETHODCALLTYPE GetErrorValue (REFPROPERTYKEY key, HRESULT *value) override { return get (errors, key, [=] (auto &v) { *value = v; }); }
	HRESULT STDMETHODCALLTYPE SetGuidValue (REFPROPERTYKEY key, REFGUID value) override { guids[key] = value; return S_OK; }
	HRESULT STDMETHODCALLTYPE GetGuidValue (REFPROPERTYKEY key, GUID *value) override { return get (guids, key, [=] (auto &v) { *value = v; }); }
	HRESULT STDMETHODCALLTYPE SetBufferValue (REFPROPERTYKEY key, BYTE *value, DWORD size) override { buffers[key] = Bytes (value, value + size); return S_OK; }
	HRESULT STDMETHODCALLTYPE GetBufferValue (REFPROPERTYKEY key, BYTE **value, DWORD *size) override
	{
		return get (buffers, key, [=] (Bytes &v) {
			*value = (BYTE *) CoTaskMemAlloc (v.size () + 1);
			memcpy (*value, v.data (), v.size ());
			*size = v.size ();
		});
	}
	HRESULT STDMETHODCALLTYPE SetIPortableDevicePropVariantCollectionValue (REFPROPERTYKEY key, IPortableDevicePropVariantCollection *value) override { collections[key] = value; return S_OK; }
	HRESULT STDMETHODCALLTYPE GetIPortableDevicePropVariantCollectionValue (REFPROPERTYKEY key, IPortableDevicePropVariantCollection **value) override { return get (collections, key, [=] (auto &v) { *value = v.Get (); (*value)->AddRef (); }); }
	UNUSED (GetCount (DWORD *))
	UNUSED (GetAt (DWORD, PROPERTYKEY *, PROPVARIANT *))
	UNUSED (SetValue (REFPROPERTYKEY, const PROPVARIANT *))
	UNUSED (GetValue (REFPROPERTYKEY, PROPVARIANT *))
	UNUSED (SetSignedIntegerValue (REFPROPERTYKEY, LONG))
	UNUSED (GetSignedIntegerValue (REFPROPERTYKEY, LONG *))
	UNUSED (SetSignedLargeIntegerValue (REFPROPERTYKEY, LONGLONG))
	UNUSED (GetSignedLargeIntegerValue (REFPROPERTYKEY, LONGLONG *))
	UNUSED (SetFloatValue (REFPROPERTYKEY, FLOAT))
	UNUSED (GetFloatValue (REFPROPERTYKEY, FLOAT *))
	UNUSED (SetKeyValue (REFPROPERTYKEY, REFPROPERTYKEY))
	UNUSED (GetKeyValue (REFPROPERTYKEY, PROPERTYKEY *))
	UNUSED (SetBoolValue (REFPROPERTYKEY, WINBOOL))
	UNUSED (GetBoolValue (REFPROPERTYKEY, WINBOOL *))
	UNUSED (SetIUnknownValue (REFPROPERTYKEY, IUnknown *))
	UNUSED (GetIUnknownValue (REFPROPERTYKEY, IUnknown **))
	UNUSED (SetIPortableDeviceValuesValue (REFPROPERTYKEY, IPortableDeviceValues *))
	UNUSED (GetIPortableDeviceValuesValue (REFPROPERTYKEY, IPortableDeviceValues **))
	UNUSED (SetIPortableDeviceKeyCollectionValue (REFPROPERTYKEY, IPortableDeviceKeyCollection *))
	UNUSED (GetIPortableDeviceKeyCollectionValue (REFPROPERTYKEY, IPortableDeviceKeyCollection **))
	UNUSED (SetIPortableDeviceValuesCollectionValue (REFPROPERTYKEY, IPortableDeviceValuesCollection *))
	UNUSED (GetIPortableDeviceValuesCollectionValue (REFPROPERTYKEY, IPortableDeviceValuesCollection **))
	UNUSED (RemoveValue (REFPROPERTYKEY))
	UNUSED (CopyValuesFromPropertyStore (IPropertyStore *))
	UNUSED (CopyValuesToPropertyStore (IPropertyStore *))
	UNUSED (Clear ())
};

/* ---- Camera ---- */

static const HRESULT gone = HRESULT_FROM_WIN32 (ERROR_DEVICE_NOT_CONNECTED);
static const std::wstring context_name = L"transfer";

class Device : public Object<IPortableDevice> {
	ComPtr<IPortableDeviceEventCallback> callback;
	pthread_t thread;
	volatile bool stopped = false;

	/* the transfer in progress */
	bool transferring = false;
	enum channel_direction direction;
	channel_message command, reply;
	Bytes data;
	size_t done, total;

	static void append (void *data, const uint8_t *more, size_t size) { ((Bytes *) data)->insert (((Bytes *) data)->end (), more, more + size); }

	static void *report (void *self)
	{
		((Device *) self)->report ();
		return nullptr;
	}

	void report ()
	{
		while (!stopped) {
			channel_message event;
			ComPtr<Values> values;

			if (channel_lost ()) {
				values.Attach (new Values);
				values->SetGuidValue (event_id, event_device_removed);
				callback->OnEvent (values.Get ());
				return;
			}
			if (!channel_event (&event)) {
				Sleep (10);
				continue;
			}
			values.Attach (new Values);
			if (event.code == 0x4002) {
				WCHAR name[16];
				swprintf (name, 16, L"o%X", event.params[0]);
				values->SetGuidValue (event_id, event_object_added);
				values->SetStringValue (object_id, name);
			} else {
				GUID id = event_vendor;
				id.Data1 = (DWORD) event.code << 16;
				values->SetGuidValue (event_id, id);
				values->SetIPortableDevicePropVariantCollectionValue (event_params, new_collection (event).Get ());
			}
			callback->OnEvent (values.Get ());
		}
	}

	HRESULT run ()
	{
		if (direction != CHANNEL_WRITE)
			data.clear ();
		return channel_run (&command, direction, data.data (), data.size (), append, &data, &reply) ? gone : S_OK;
	}

	void put_reply (IPortableDeviceValues *out)
	{
		out->SetUnsignedIntegerValue (response_code, reply.code);
		out->SetIPortableDevicePropVariantCollectionValue (response_params, new_collection (reply).Get ());
	}

	HRESULT answer (IPortableDeviceValues *in, IPortableDeviceValues *out)
	{
		GUID category;
		ULONG id, code, size;
		ULONGLONG size64;
		DWORD count;
		LPWSTR name = nullptr;
		BYTE *bytes;
		ComPtr<IPortableDevicePropVariantCollection> params;

		if (FAILED (in->GetGuidValue (command_category, &category)) || category != mtp || FAILED (in->GetUnsignedIntegerValue (command_id, &id)))
			return E_INVALIDARG;
		if (id == MTP_NO_DATA || id == MTP_DATA_TO_READ || id == MTP_DATA_TO_WRITE) {
			if (transferring)
				return HRESULT_FROM_WIN32 (ERROR_BUSY);
			if (FAILED (in->GetUnsignedIntegerValue (operation_code, &code)) ||
			    FAILED (in->GetIPortableDevicePropVariantCollectionValue (operation_params, &params)))
				return E_INVALIDARG;
			command = {};
			command.code = code;
			params->GetCount (&count);
			for (DWORD i = 0; i < count; i++) {
				PROPVARIANT value;
				params->GetAt (i, &value);
				command.params[command.count++] = value.ulVal;
			}
			done = 0;
		} else {
			if (!transferring || FAILED (in->GetStringValue (transfer_context, &name)) || name != context_name)
				return E_INVALIDARG;
			CoTaskMemFree (name);
		}
		if (channel_lost ())
			return gone;

		switch (id) {
		case MTP_NO_DATA:
			direction = CHANNEL_NO_DATA;
			if (run ())
				return gone;
			put_reply (out);
			return S_OK;
		case MTP_DATA_TO_READ:
			direction = CHANNEL_READ;
			if (run ())
				return gone;
			total = data.size ();
			out->SetUnsignedIntegerValue (transfer_total, total);
			break;
		case MTP_DATA_TO_WRITE:
			direction = CHANNEL_WRITE;
			if (FAILED (in->GetUnsignedLargeIntegerValue (transfer_total, &size64)))
				return E_INVALIDARG;
			total = size64;
			data.clear ();
			break;
		case MTP_READ_DATA:
			if (direction != CHANNEL_READ || FAILED (in->GetUnsignedIntegerValue (transfer_to_read, &size)) ||
			    FAILED (in->GetBufferValue (transfer_data, &bytes, &count)) || count < size)
				return E_INVALIDARG;
			CoTaskMemFree (bytes);
			size = std::min (size, (ULONG) (total - done));
			out->SetBufferValue (transfer_data, data.data () + done, size);
			done += size;
			return S_OK;
		case MTP_WRITE_DATA:
			if (direction != CHANNEL_WRITE || FAILED (in->GetUnsignedIntegerValue (transfer_to_write, &size)) ||
			    FAILED (in->GetBufferValue (transfer_data, &bytes, &count)) || count != size)
				return E_INVALIDARG;
			append (&data, bytes, size);
			CoTaskMemFree (bytes);
			return S_OK;
		case MTP_END_TRANSFER:
			transferring = false;
			if (direction == CHANNEL_WRITE && (data.size () != total || run ()))
				return E_FAIL;
			put_reply (out);
			return S_OK;
		}
		transferring = true;
		out->SetStringValue (transfer_context, context_name.c_str ());
		out->SetUnsignedIntegerValue (transfer_best_size, 1 << 18);
		return S_OK;
	}

public:
	HRESULT STDMETHODCALLTYPE Open (LPCWSTR, IPortableDeviceValues *client) override
	{
		LPWSTR name;
		if (FAILED (client->GetStringValue (client_name, &name)))
			return E_INVALIDARG;
		CoTaskMemFree (name);
		return channel_open ("") ? gone : S_OK;
	}
	HRESULT STDMETHODCALLTYPE SendCommand (DWORD, IPortableDeviceValues *in, IPortableDeviceValues **out) override
	{
		*out = new Values;
		(*out)->SetErrorValue (command_result, answer (in, *out));
		return S_OK;
	}
	HRESULT STDMETHODCALLTYPE Advise (DWORD, IPortableDeviceEventCallback *to, IPortableDeviceValues *, LPWSTR *cookie) override
	{
		callback = to;
		*cookie = copy (L"cookie");
		return pthread_create (&thread, nullptr, report, this) ? E_FAIL : S_OK;
	}
	HRESULT STDMETHODCALLTYPE Unadvise (LPCWSTR) override
	{
		stopped = true;
		pthread_join (thread, nullptr);
		return S_OK;
	}
	HRESULT STDMETHODCALLTYPE Close () override { return S_OK; }
	UNUSED (Content (IUnknown **))
	UNUSED (Capabilities (IUnknown **))
	UNUSED (Cancel ())
	UNUSED (GetPnPDeviceID (LPWSTR *))
};

/* List of cameras, starting with one that is not on USB. */

class Manager : public Object<IPortableDeviceManager> {
public:
	HRESULT STDMETHODCALLTYPE GetDevices (LPWSTR *ids, DWORD *count) override
	{
		channel_camera camera;
		std::vector<std::wstring> found = { L"SWD#WPDBUSENUM#{0123}#0000" };

		if (channel_list (&camera, 1)) {
			WCHAR id[128];
			swprintf (id, 128, L"\\\\?\\usb#vid_%04x&pid_%04x&mi_00#7&1&0&0000#{6ac27878-a6fa-4155-ba85-f98f491d4f33}", camera.vendor, camera.product);
			found.push_back (id);
		}
		for (size_t i = 0; ids && i < *count && i < found.size (); i++)
			ids[i] = copy (found[i]);
		*count = found.size ();
		return S_OK;
	}
	HRESULT STDMETHODCALLTYPE RefreshDeviceList () override { return S_OK; }
	HRESULT STDMETHODCALLTYPE GetDeviceFriendlyName (LPCWSTR, WCHAR *name, DWORD *size) override
	{
		channel_camera camera;
		if (!channel_list (&camera, 1))
			return E_FAIL;
		*size = swprintf (name, *size, L"%hs", camera.name);
		return S_OK;
	}
	UNUSED (GetDeviceDescription (LPCWSTR, WCHAR *, DWORD *))
	UNUSED (GetDeviceManufacturer (LPCWSTR, WCHAR *, DWORD *))
	UNUSED (GetDeviceProperty (LPCWSTR, LPCWSTR, BYTE *, DWORD *, DWORD *))
	UNUSED (GetPrivateDevices (LPWSTR *, DWORD *))
};

/* Registers itself in this process as the classes of the system. */

template <class Class>
class Factory : public Object<IClassFactory> {
public:
	HRESULT STDMETHODCALLTYPE CreateInstance (IUnknown *, REFIID, void **object) override { *object = new Class; return S_OK; }
	HRESULT STDMETHODCALLTYPE LockServer (WINBOOL) override { return S_OK; }
};

template <class Class>
static void
add_class (REFCLSID clsid)
{
	DWORD cookie;
	CoRegisterClassObject (clsid, new Factory<Class>, CLSCTX_INPROC_SERVER, REGCLS_MULTIPLEUSE, &cookie);
}

static const int registered = [] {
	CoInitializeEx (nullptr, COINIT_MULTITHREADED);
	add_class<Device> (clsid_device);
	add_class<Manager> (clsid_manager);
	add_class<Collection> (clsid_params);
	add_class<Values> (clsid_values);
	return 0;
} ();
