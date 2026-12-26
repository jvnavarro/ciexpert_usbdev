class usb20_agent_cfg extends dv_base_agent_cfg;  // from the CIP library

  `uvm_object_utils(usb20_agent_cfg)
  bit pinflip           = 1'b0;  // 1: swap the D+ and D- pins on the bus
  bit single_bit_se0    = 1'b0;  // 1: drive 1 SE0 bit time as EOP (instead of 2)
  bit allow_invalid_pid  = 1'b0; // 1: downgrade host invalid-PID monitor error to info
  bit allow_bitstuff_err = 1'b0; // 1: expect host-injected bitstuff errors without UVM_ERROR
  bit check_dut_crc16 = 1'b0;    // 1: validate CRC16 of DUT DATA packets
  bit check_dut_bitstuff = 1'b0; // 1: validate bit stuffing of DUT DATA packets

  function new(string name = "usb20_agent_cfg");
    super.new(name);
  endfunction

endclass
